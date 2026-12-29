// Smoke tests for the blades page: npm test. Each test loads the page fresh
// on the mock (src/mock.ts) and drives it with keys, as a keyboard or a pad
// (gamepad.ts turns buttons into the same keys) would.

import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { pathToFileURL } from "node:url";
import { themes } from "../tools/build-theme.mjs";
import { withBlades } from "./harness.mjs";

const BLADES = ["home", "graphics", "controller", "audio", "profiles", "system"];
const focusedRow = "document.querySelector('.blade[data-state=open] .menu-row[data-focused=true] span')?.textContent";
const focusedSubRow =
  "document.querySelector('.subblade-row[data-focused=true] :is(.subblade-name, .subblade-label)')?.textContent";
const subLegend = "[...document.querySelectorAll('.subblade .legend-entry')].map((e) => e.textContent).join(' | ')";

function expect(condition, message) {
  if (!condition) throw new Error(message);
}

async function downTo(page, label, limit = 30) {
  for (let i = 0; i < limit; i++) {
    if ((await page.eval(focusedRow)) === label) return;
    await page.key("ArrowDown");
  }
  throw new Error(`no row "${label}"`);
}

// Serve the separate release files as a mock macXenos catalog. Exercise
// the same free download button a clean public install sees.
async function downloadDemo(page, base) {
  await page.open(base, "#system");
  await page.eval(`(async () => {
    await navigator.storage.getDirectory().then(r => r.removeEntry("themes", {recursive:true})).catch(()=>{});
    localStorage.clear();
  })()`);
  await page.open(base, "#system");
  expect(await page.eval("!document.querySelector('.theme-scene')"), "no bundled demo");
  const offer = "[...document.querySelectorAll('#system button')].find(b => b.textContent.includes('↓ Comet Cat') && !b.disabled)";
  for (let i=0;i<50 && !await page.eval("!!"+offer);i++) await new Promise(r=>setTimeout(r,100));
  await page.eval(offer + ".click()");
  for (let i=0;i<150 && !(await page.eval("!!document.querySelector('.theme-scene')"));i++)
    await new Promise(r=>setTimeout(r,100));
  expect(await page.eval("localStorage.getItem('macxenos-theme') === 'pack:Comet Cat' && !localStorage.getItem('macxenos-art-pack:Comet Cat')"), "downloaded to disk");
}

/** Installs a theme from its sources, in an Experimental build unless told
    otherwise. The look it opens in, or why it was refused. */
async function addTheme(page, base, slug, supporter = true) {
  await page.open(base);
  await page.eval(`localStorage.${supporter ? "setItem('test-supporter', '1')" : "removeItem('test-supporter')"}`);
  await page.open(base);
  return page.eval(`(async () => {
    const { install, openingId } = await import("/src/ui/theme-pack.ts");
    const text = await (await fetch("/theme-packs/${slug}.macxenostheme")).text();
    try { return openingId(await install(new File([text], "${slug}.macxenostheme"))); }
    // An earlier test may have left it.
    catch (e) { return e.message === "Duplicate" ? openingId("pack:" + JSON.parse(text).name) : e.message; }
  })()`);
}

const tests = {
  async "Texture jobs show progress and guard unavailable tools and gameplay"(page, base) {
    await page.open(base, "#graphics");
    await downTo(page, "High-resolution textures");
    await page.key("Enter");
    const tools = () => page.eval("[...document.querySelectorAll('button')].filter(b => /^(Scan game|Upscale dumped|Convert captures)/.test(b.textContent)).map(b => b.getAttribute('aria-disabled') === 'true')");
    const job = (editable, textureJob) => page.eval(`(async () => {
      const n = await import('/src/native.ts');
      const state = structuredClone(n.getNative());
      state.console.editable = ${editable};
      state.textureJob = { ...state.textureJob, ...${JSON.stringify(textureJob)} };
      window.__xeniaReceive(JSON.stringify(state));
      await new Promise(r => setTimeout(r, 150));
    })()`);
    await job(true, { available: false, running: false });
    expect((await tools()).join() === "true,true,true,true", "unconfigured worker actions are unavailable");
    await job(true, { available: true, running: false });
    expect((await tools()).join() === "false,false,false,false", "available once configured");
    await job(true, { available: true, running: true, state: "running", message: "Upscaling textures…", completed: 100, total: 6662, phase: "upscaling" });
    expect((await tools()).every(Boolean), "no second job during one");
    const bar = "document.querySelector('.texture-bar')";
    expect(await page.eval(bar + ".querySelector('[role=progressbar]').getAttribute('aria-valuenow') === '100' && " + bar + ".textContent.includes('100 / 6662')"), "worker progress is displayed");
    expect(await page.eval(bar + ".querySelector('button').textContent === 'Cancel' && !" + bar + ".querySelector('button').disabled"), "the job can be canceled");
    await job(false, { available: true, running: false });
    expect(await page.eval("!" + bar), "the bar goes with the job");
    expect((await tools()).every(Boolean), "gameplay prevents preparation");
  },

  async "Saved textures: what isn't needed goes in three presses, and a set can be kept"(page, base) {
    await page.open(base, "#texture-cache");
    const rows = () => page.eval("[...document.querySelectorAll('.texture-cache-row')].map(r => r.getAttribute('aria-checked')).join()");
    const sets = () => page.eval("import('/src/native.ts').then(n => n.getNative().textureJob.cacheEntries.map(e => e.filter + (e.keep ? ' kept' : '')).join())");
    const all = "metalfx-2x kept,coreml-2x-PiperSR_2x";
    expect(await rows() === "false,false,false", "a row for what isn't needed, then the sets: " + await rows());
    // X keeps or lets go the highlighted set while nothing is picked.
    await page.key("ArrowDown");
    await page.key("x");
    expect(await sets() === "metalfx-2x,coreml-2x-PiperSR_2x", "no longer kept: " + await sets());
    await page.key("x");
    expect(await sets() === all, "kept again: " + await sets());
    await page.key("ArrowUp");
    await page.key("Enter");
    expect(await rows() === "true,false,true", "only the unused set is picked: " + await rows());
    await page.key("x");
    expect(await sets() === all, "one press deletes nothing");
    await page.key("ArrowDown");
    await page.key("x");
    expect(await sets() === all, "moving away takes the first press back");
    await page.key("x");
    expect(await sets() === "metalfx-2x kept", "deleted: " + await sets());
    expect(await rows() === "false", "nothing left that isn't needed: " + await rows());
  },

  async "The FPS counter's second line is offered with the counter on"(page, base) {
    await page.open(base, "#graphics/fps");
    const pane = "document.querySelector('#graphics-fps-detail')";
    const boxes = pane + ".querySelectorAll('input[type=checkbox]').length";
    const value = "import('/src/native.ts').then(n => n.getNative().cvars.show_fps_renderer.value)";
    expect(await page.eval(boxes) === 0, "not with the counter off");
    await page.key("Enter");
    await page.key("ArrowRight");
    expect(await page.eval(boxes) === 1 && await page.eval(value) === false, "offered, and off");
    await page.key("ArrowDown");
    await page.key("Enter");
    expect(await page.eval(value) === true, "turned on");
    expect(/M3 2x/.test(await page.eval(pane + ".textContent")), "with an example");
  },

  async "The first time High-resolution textures is opened, a pop-up says what it takes"(page, base) {
    const notice = "!!document.querySelector('#texture-storage-notice[open]')";
    const at = "document.documentElement.dataset.submenu";
    const row = "document.querySelector('.blade[data-state=open] .menu-row[data-focused=true]')";
    const forget = "localStorage.removeItem('macxenos-texture-storage-notice')";
    // The Graphics blade starts on that row, which is not opening it.
    await page.open(base, "#graphics");
    expect(!await page.eval(notice), "not on the way past");
    await page.key("Enter");
    expect(await page.eval(notice), "A opens the page, and the notice");
    const text = await page.eval("document.querySelector('#texture-storage-notice').textContent");
    expect(/10 GB or more/.test(text) && /external drive/.test(text) && /Storage limit50 GB/.test(text), text);
    // Its keys are its own.
    await page.key("ArrowRight");
    expect(await page.eval("document.activeElement.textContent.includes('Choose')"), "→ goes to the folder button");
    await page.key("ArrowLeft");
    // Not answered yet: it comes back.
    await page.open(base, "#graphics");
    await page.key("Enter");
    expect(await page.eval(notice), "still unanswered");
    await page.key("a");
    expect(!await page.eval(notice) && await page.eval(at) === "on", "on to the page");
    expect(await page.eval("!!document.activeElement.closest('#graphics-texture-packs-detail')"), "focus is back in the page");
    await page.key("b");
    await page.key("Enter");
    expect(!await page.eval(notice), "once only");
    await page.open(base, "#graphics");
    await page.key("Enter");
    expect(!await page.eval(notice), "also after a restart");

    // By pointer: the row, or straight to an option, which still applies.
    for (const [what, target] of [["row", row], ["option", "document.querySelector('#graphics-texture-packs-detail [role=radio][aria-checked=false]')"]]) {
      await page.eval(forget);
      await page.open(base, "#graphics");
      const option = await page.eval(`(() => { const o = ${target}; o.click(); return o.textContent; })()`);
      await new Promise(r => setTimeout(r, 100));
      expect(await page.eval(notice), "a click on the " + what);
      if (what === "option") expect(await page.eval("document.querySelector('#graphics-texture-packs-detail [role=radio][aria-checked=true]').textContent") === option, "the option clicked is chosen");
      await page.key("Escape");
      expect(!await page.eval(notice), "Escape answers it");
    }
    // The folder, from the notice.
    await page.eval(forget);
    await page.open(base, "#graphics");
    await page.key("Enter");
    await page.key("ArrowRight");
    await page.key("Enter");
    expect(!await page.eval(notice) && await page.eval("import('/src/native.ts').then(n => !!n.getNative().cvars.texture_pack_path.value)"), "a folder is chosen");
    // Other pages have no such thing.
    await page.eval(forget);
    await page.open(base, "#graphics/resolution");
    await page.key("Enter");
    expect(!await page.eval(notice), "not on another page");

    // Themes, day and night: above their windows, and readable on their sheets.
    for (const dir of themes()) for (const look of ["pack:", "day:"]) {
      const opening = await addTheme(page, base, basename(dir));
      expect(/^(pack|day):/.test(opening), basename(dir) + ": " + opening);
      const slug = look + basename(dir);
      await page.eval(`${forget}; localStorage.setItem("macxenos-theme", ${JSON.stringify(look + opening.replace(/^\w+:/, ""))})`);
      await page.open(base, "#graphics/texture-packs");
      // A theme's own first question comes first.
      for (let i = 0; i < 3 && await page.eval("!!document.querySelector('dialog[open], .offer')"); i++) await page.key("b");
      expect(!await page.eval(notice), slug + ": not by itself");
      await page.eval(row + ".click()");
      await new Promise(r => setTimeout(r, 100));
      expect(await page.eval(notice), slug + ": opened");
      expect(await page.eval(`(() => {
        const box = document.querySelector("#texture-storage-notice"), { x, y, right, bottom } = box.getBoundingClientRect();
        return x >= 0 && y >= 0 && right <= innerWidth && bottom <= innerHeight && box.scrollHeight <= box.clientHeight + 1
          && [...box.querySelectorAll("button")].every(b => { const r = b.getBoundingClientRect(); return b.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)); });
      })()`), slug + ": all of it is in view and on top");
      expect(await page.eval(`(() => {
        const paint = new OffscreenCanvas(1, 1).getContext("2d");
        const light = part => {
          paint.clearRect(0, 0, 1, 1);
          paint.fillStyle = getComputedStyle(document.querySelector("#texture-storage-notice " + part)).color;
          paint.fillRect(0, 0, 1, 1);
          const [r, g, b] = paint.getImageData(0, 0, 1, 1).data;
          return r + g + b > 382;
        };
        return light("h2") === light("p") && light("p") === light("dd");
      })()`), slug + ": its small print is as light or dark as the rest");
      await page.key("Enter");
      expect(!await page.eval(notice) && await page.eval(at) === "on", slug + ": on to the page");
    }
  },

  async "A page made for Blades is readable in every theme, which knows nothing of it"(page, base) {
    // The color a text really has, as its brightness from 0 to 1.
    const light = selector => page.eval(`(() => {
      const paint = new OffscreenCanvas(1, 1).getContext("2d");
      paint.fillStyle = getComputedStyle(document.querySelector(${JSON.stringify(selector)})).color;
      paint.fillRect(0, 0, 1, 1);
      const [r, g, b] = paint.getImageData(0, 0, 1, 1).data;
      return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
    })()`);
    for (const slug of themes().map(dir => basename(dir))) {
      const opening = await addTheme(page, base, slug);
      expect(/^(pack|day):/.test(opening), slug + ": " + opening);
      for (const look of ["pack:", "day:"]) {
        await page.eval(`localStorage.setItem("macxenos-theme", ${JSON.stringify(look + opening.replace(/^\w+:/, ""))})`);
        await page.open(base, "#texture-cache");
        await page.key("ArrowDown");
        const row = await light(".texture-cache-row:not([data-focused=true]) .subblade-label");
        for (const part of [".subblade-section", ".subblade-card-head", ".subblade-card-body", ".texture-cache-button"]) {
          const text = await light(part);
          // On one sheet, text is light throughout or dark throughout. A
          // card's title may be white on a bar of its own.
          expect(part === ".subblade-card-head" ? text > 0.5 || row < 0.5 : text > 0.5 === row > 0.5,
            `${look}${slug}: ${part} is ${text.toFixed(2)} beside rows of ${row.toFixed(2)}`);
        }
      }
    }
  },

  async "LB and RB leave an open setting as it is and change blade"(page, base) {
    for (const theme of ["system", "pack:Comet Cat"]) {
      if (theme !== "system") await downloadDemo(page, base);
      await page.open(base, "#system/motion");
      await page.key("Enter");
      const at = "document.documentElement.dataset.submenu + ' ' + location.hash.split('/')[0]";
      expect(await page.eval(at) === "on #system", theme + ": pane open, " + await page.eval(at));
      const before = await page.eval("JSON.stringify(localStorage)");
      await page.eval(`(async () => {
        __xeniaPad("lb", true); await new Promise(r => setTimeout(r, 80));
        __xeniaPad("lb", false); await new Promise(r => setTimeout(r, 300));
      })()`);
      expect(await page.eval(at) === "off #profiles", theme + ": one press goes to the blade before, " + await page.eval(at));
      expect(await page.eval("JSON.stringify(localStorage)") === before, theme + ": no setting changed");
    }
  },
  async "A theme download may be slow but not silent"(page, base) {
    await page.open(base, "#home");
    const got = await page.eval(`(async () => {
      const { download } = await import('/src/ui/theme-updates.ts');
      const later = window.setTimeout, original = window.fetch;
      const wait = ms => new Promise(r => later(r, ms));
      window.setTimeout = (run, ms, ...rest) => later(run, ms === 20000 ? 300 : ms, ...rest);
      const serve = parts => window.fetch = async (url, { signal }) => new Response(new ReadableStream({ async start(c) {
        signal.addEventListener('abort', () => c.error(signal.reason));
        for (let i = 0; i < parts; i++) { c.enqueue(new Uint8Array(10)); await wait(100); }
        if (parts > 1) c.close();
      } }));
      try {
        serve(8);
        const slow = (await download('test.macxenostheme', 1000)).size;
        serve(1);
        return [slow, await download('test.macxenostheme', 1000).then(() => 'finished', () => 'stopped')];
      } finally { window.setTimeout = later; window.fetch = original; }
    })()`);
    expect(got.join() === "80,stopped", "got " + got);
  },
  async "A damaged theme file does not keep its theme from being installed again"(page, base) {
    await downloadDemo(page, base);
    const files = "import('/src/ui/theme-files.ts').then(m => m.themeFile({action:'list'}))";
    await page.eval(`(async () => {
      const [file] = await ${files};
      const folder = await (await navigator.storage.getDirectory()).getDirectoryHandle('themes');
      const out = await (await folder.getFileHandle(file)).createWritable();
      await out.write('{'); await out.close();
      localStorage.removeItem('macxenos-theme');
    })()`);
    await page.open(base, "#system/theme");
    await page.eval("[...document.querySelectorAll('#system button')].find(b=>b.textContent.startsWith('↓ Comet Cat')).click()");
    await new Promise(r => setTimeout(r, 1500));
    expect(await page.eval("!!document.querySelector('.theme-scene')"), "installed and showing: " + await page.eval("document.querySelector('#system [role=status]')?.textContent"));
    await page.open(base, "#system/theme");
    expect(await page.eval("!!document.querySelector('.theme-scene')") && (await page.eval(files)).length === 2, "still there after a restart, beside the damaged file");
  },

  async "Comet Cat list rows load only on a Theme visit, persist offline and respect editions"(page, base) {
    await page.open(base, "#home");
    await page.eval("navigator.storage.getDirectory().then(d=>d.removeEntry('themes',{recursive:true})).catch(()=>{});localStorage.clear()");
    expect(await page.eval("themeRequests.length === 0"), "no browsing on Home");
    await page.open(base, "#system");
    const cards = "[...document.querySelectorAll('#system button')].filter(b=>b.textContent.startsWith('↓ '))";
    expect(await page.eval("themeRequests.join() === 'index.json,comet-cat-night.jpg'"), "catalog and one shared preview");
    expect(await page.eval(cards + ".every(b=>b.querySelector('img')?.naturalWidth > 0 && b.querySelector('.theme-release')?.textContent.startsWith('v') && b.querySelector('small')?.textContent==='Cosmic rests on an oak branch beneath the northern lights.')"), "version and short description displayed");
    expect(await page.eval(cards + ".map(b=>b.getAttribute('aria-disabled')).join() === '' && " + cards + ".length === 1"), "only the free demo can be downloaded");
    expect(await page.eval(`(() => {
      const s = document.querySelector('.theme-patrons'), card = s.querySelector('.theme-locked');
      return !s.contains(${cards}[0]) && !s.querySelector('button') && s.querySelectorAll('.theme-locked').length === 1 &&
        document.querySelector('.theme-picker').compareDocumentPosition(${cards}[0]) & Node.DOCUMENT_POSITION_FOLLOWING &&
        ${cards}[0].compareDocumentPosition(s) & Node.DOCUMENT_POSITION_FOLLOWING &&
        s.querySelector('h3').textContent === 'Patreon Only' &&
        s.querySelector('h3 a').href === 'https://www.patreon.com/dmug' &&
        card.querySelector('b').textContent === 'Extra' && !!card.querySelector('svg[aria-label=Locked]') &&
        card.querySelector('small').textContent.startsWith('Cosmic the tuxedo cat') && card.querySelector('img')?.naturalWidth > 0 && !!card.querySelector('.theme-release') &&
        document.querySelectorAll('#system .pane-link[href*=patreon]').length === 1;
    })()`), "Patreon themes ruled off, each with a lock and what it is");
    expect(await page.eval("![...document.querySelectorAll('#system button')].find(b=>b.textContent==='Install from file…')?.hasAttribute('aria-disabled')"), "third-party file import enabled on public builds");
    await page.eval("document.querySelector('.theme-locked').click()");
    expect(await page.eval("themeRequests.length===2"), "locked package not requested");
    await page.eval("localStorage.setItem('test-no-network','1')");
    await page.open(base, "#system");
    expect(await page.eval(cards + ".length===1 && " + cards + ".every(b=>b.getAttribute('aria-disabled')==='true' && b.querySelector('img')?.naturalWidth > 0 && b.querySelector('.theme-release')?.textContent.startsWith('v') && b.querySelector('small')?.textContent==='Cosmic rests on an oak branch beneath the northern lights.')"), "offline cache and unavailable downloads");
    await page.eval("localStorage.removeItem('test-no-network');localStorage.setItem('test-supporter','1')");
    await page.open(base, "#system");
    expect(await page.eval("themeRequests.join()==='index.json' && " + cards + ".length===2 && " + cards + ".every(b=>!b.hasAttribute('aria-disabled'))"), "supporter access without image requests");
    expect(await page.eval("!document.querySelector('.theme-patrons')"), "no such division for supporters");
    await page.eval("window.dispatchEvent(new Event('offline'))");
    expect(await page.eval(cards + ".every(b=>b.hasAttribute('aria-disabled'))"), "offline locks both downloads");
    await page.eval("window.dispatchEvent(new Event('online'))");
    await new Promise(r=>setTimeout(r,250));
    expect(await page.eval(cards + ".every(b=>!b.hasAttribute('aria-disabled'))"), "reconnect refresh");
  },
  async "Comet Cat switches back to Blades and returns from disk offline"(page, base) {
    await downloadDemo(page, base);
    await page.eval("localStorage.setItem('test-no-network','1')");
    await page.open(base, "#system/theme");
    await page.key("Enter");
    const picker = "document.querySelector('#system .theme-picker')";
    expect(await page.eval(picker+".firstElementChild.querySelector('b').textContent === 'Blades' && document.activeElement.querySelector('b').textContent==='Comet Cat'"), "Blades first and active theme focused");
    expect(await page.eval(picker+".querySelectorAll('img').length === 2 && [..."+picker+".querySelectorAll('img')].every(img => img.naturalWidth > 0)"), "Blades and installed theme previews offline");
    expect(await page.eval(picker+".firstElementChild.getBoundingClientRect().bottom <= document.activeElement.getBoundingClientRect().top && document.activeElement.querySelector('.theme-release').textContent.startsWith('v')"), "one theme per row with installed version");
    await page.key("ArrowUp");
    expect(await page.eval("document.activeElement.querySelector('b').textContent==='Blades' && !!document.querySelector('.theme-scene')"), "preview before applying");
    await page.key("Enter");
    expect(await page.eval("!document.querySelector('.theme-scene') && !localStorage.getItem('macxenos-theme')"), "Blades restored");
    await page.eval(picker + ".lastElementChild.click()");
    expect(await page.eval("!!document.querySelector('.theme-scene') && !themeRequests.some(file => file.endsWith('.macxenostheme'))"), "offline switch without a new download");
  },
  async "Comet Cat intro consumes the first press and fades in on its own"(page, base) {
    await downloadDemo(page, base);
    try {
      await page.call("Emulation.setEmulatedMedia", {features:[
        {name:"prefers-reduced-motion", value:"no-preference"}
      ]});
      await page.eval("localStorage.setItem('macxenos-theme','pack:Comet Cat')");
      await page.open(base);
      expect(await page.eval("document.documentElement.dataset.intro === 'watch' && getComputedStyle(document.querySelector('.tile-nav')).opacity === '0'"), "starts with just the scene");
      const scales = "[...document.querySelectorAll('.theme-scene [data-depth]')].map(e => Number(getComputedStyle(e).scale))";
      const [far, near] = await page.eval(scales);
      expect(far < near && near < 1, "distant peaks zoom less than foothills");
      const covered = "[...document.querySelectorAll('.theme-scene [data-depth] img')].every(img=>{const b=img.getBoundingClientRect();return b.left<=0 && b.right>=innerWidth && b.bottom>=innerHeight})";
      expect(await page.eval(covered), "ridge coverage in intro");
      expect(await page.eval("[...document.querySelectorAll('.galaxy > img + .stars')].length === 2 && [...document.querySelectorAll('.stars')].every(c => c.dataset.stars > 100)"), "finds the stars in both skies");
      await page.key("Enter");
      await new Promise(resolve => setTimeout(resolve, 300));
      expect(await page.eval("!document.documentElement.dataset.intro && document.querySelector('.deck').hidden"), "skip did not open a category");
      expect((await page.eval(scales))[0] > far, "mountains follow the intro skip");
      // A WebGL canvas can only be read in the frame it was drawn in, so look at
      // every frame for a while. One picture, or that and blanks, is no twinkle.
      expect(await page.eval(`(async () => {
        const stars = document.querySelector(".stars"), small = document.createElement("canvas"), seen = new Set();
        if (!stars.getContext("webgl")) return true;
        small.width = 480; small.height = 270;
        const pen = small.getContext("2d", { willReadFrequently: true });
        for (let i = 0; i < 90 && seen.size < 5; i++) {
          await new Promise(requestAnimationFrame);
          pen.clearRect(0, 0, 480, 270);
          pen.drawImage(stars, 0, 0, 480, 270);
          seen.add(small.toDataURL());
        }
        return seen.size >= 5;
      })()`), "stars twinkle");
      await page.eval("document.querySelector('.tile-nav button[aria-controls=system]').click()");
      await page.key("Enter");
      await new Promise(r=>setTimeout(r,950));
      expect(await page.eval(covered), "ridge coverage at theme picker zoom");
      await page.open(base);
      await new Promise(resolve => setTimeout(resolve, 250));
      expect(await page.eval("document.documentElement.dataset.intro === 'reveal'"), "repeat launch pulls back immediately without the 4s pause");
      await new Promise(resolve => setTimeout(resolve, 1650));
      expect(await page.eval("!document.documentElement.dataset.intro && getComputedStyle(document.querySelector('.tile-nav')).opacity === '1'"), "repeat launch reveal completes");
      await page.eval("localStorage.removeItem('macxenos-theme-intro-seen')");
      await page.open(base);
      await new Promise(resolve => setTimeout(resolve, 2950));
      expect(await page.eval("document.documentElement.dataset.intro === 'watch'"), "first launch waits four seconds");
      await new Promise(resolve => setTimeout(resolve, 2500));
      expect(await page.eval("!document.documentElement.dataset.intro && getComputedStyle(document.querySelector('.tile-nav')).opacity === '1'"), "automatic reveal");
    } finally {
      await page.media("dark");
    }
  },
  async "Comet Cat shares navigation, respects still mode and installs offline themes"(page, base) {
    await downloadDemo(page, base);
    await page.eval("localStorage.setItem('macxenos-texture-storage-notice', 'seen')");
    await page.open(base, "#home");
    expect(await page.eval("document.querySelector('.tile-nav [aria-current]')?.textContent === 'home'"), "home tile");
    expect(await page.eval("!!document.querySelector('.moonlit-oak:only-child')"), "night oak rendered");
    expect(await page.eval("document.querySelectorAll('.theme-scene img').length >= 5 && document.querySelector('.theme-scene').getAnimations({subtree:true}).every(a => a.playState === 'paused')"), "reduced motion");
    expect(await page.eval("document.querySelectorAll('.galaxy').length === 2 && getComputedStyle(document.querySelector('.galaxy')).translate === 'none'"), "still sky");
    const shade = "Number(getComputedStyle(document.querySelector('.theme-vignette')).opacity)";
    const night = await page.eval(shade);
    await page.key("y");
    expect(night > 0 && night < await page.eval(shade), "lighter vignette at night");
    expect(await page.eval("!!document.querySelector('.gorge') && !document.querySelector('.moonlit-oak, .theme-scene img') && localStorage.getItem('macxenos-theme') === 'day:Comet Cat'"), "day scene");
    expect(await page.eval("!!document.querySelector('.theme-scene > canvas') && !document.querySelector('.theme-scene > div[hidden]')"), "day cat has only the WebGL model");
    expect(await page.eval("!!document.querySelector('.cloud-bank') && document.querySelector('.theme-scene').getAnimations({subtree:true}).every(a=>a.playState === 'paused')"), "day weather and still mountains");
    await page.key("y");
    expect(await page.eval("!document.querySelector('.gorge') && !!document.querySelector('.tile-nav')"), "night scene");
    expect(await page.eval("!!document.querySelector('.theme-scene > canvas') && !document.querySelector('.theme-scene > div[hidden]')"), "night cat has only the WebGL model");
    expect(await page.eval("document.querySelector('.deck').hidden && document.querySelector('.deck').dataset.panel === 'false'"), "top row, no panel");
    await page.key("ArrowDown");
    expect(await page.eval("!document.querySelector('.deck').hidden && !document.querySelector('#home .menu-aside').offsetWidth"), "category opens one list");
    await page.key("ArrowDown");
    expect(await page.eval("Number(document.documentElement.style.getPropertyValue('--row')) > 0"), "row focus");
    await page.key("ArrowRight");
    expect(await page.eval("document.querySelector('.tile-nav [aria-current]')?.textContent === 'graphics'"), "next tile");
    await page.key("Enter");
    expect(await page.eval("!document.querySelector('#graphics .menu-list').offsetWidth && document.querySelector('#graphics .menu-aside').offsetWidth > 0"), "options replace list");
    await page.key("b");
    await page.key("b");
    expect(await page.eval("document.querySelector('.deck').hidden"), "back to top row");
    await page.key("b");
    await page.key("Enter");
    await downTo(page, "All games");
    await page.key("Enter");
    expect(await page.eval("document.querySelector('.subblade-layer[data-entered] .tile-owner')?.textContent.includes('dmug')"), "library overlay");
    await page.key("b");
    await new Promise(resolve => setTimeout(resolve, 700));
    expect(await page.eval("document.activeElement.textContent.startsWith('All games')"), "return from overlay");
    await page.key("b");
    await page.eval("document.querySelector('.tile-nav button[aria-controls=system]').click()");
    await page.key("Enter");
    // The version selector precedes this switch when several releases fit.
    for (let i=0;i<4 && !await page.eval("document.activeElement.textContent.startsWith('Menu background')");i++)
      await page.key("ArrowDown");
    expect(await page.eval("getComputedStyle(document.querySelector('#system .blade-inner')).backgroundImage.includes('linear-gradient')"), "soft menu gradient");
    await page.key("Enter");
    expect(await page.eval("document.querySelector('.deck').dataset.panel === 'true'"), "menu background on");
    expect(await page.eval(`[...document.querySelectorAll('.tile-nav[data-panel=true] button')].every(button => {
      const style = getComputedStyle(button);
      return style.backgroundColor === "rgba(0, 0, 0, 0)" && style.backgroundImage === "none" && style.outlineStyle === "none";
    })`), "Comet Cat keeps menu shading off the icons");
    expect(await page.eval(`!!document.querySelector('#system .theme-locked') && !document.querySelector('#system .theme-locked button')`), "Patreon theme offers no download");
    await page.eval(`window.Audio = class extends Audio {
      constructor(src) { super(src); this.muted = true; window.themeTrack = this; }
    }`);
    await page.key("ArrowDown");
    expect(await page.eval("!window.themeTrack"), "ambience defaults off");
    await page.key("Enter");
    await new Promise(resolve => setTimeout(resolve, 400));
    expect(await page.eval("themeTrack.loop && themeTrack.currentTime > 0"), "embedded MP3 plays");
    await page.key("ArrowDown");
    const cricket = "document.querySelector('#system [aria-label=\"Crickets · Density\"] [aria-checked=true]')";
    expect(await page.eval(cricket + "?.textContent === '1×'"), "normal cricket density");
    await page.eval("window.defaultLoop = themeTrack.src; window.level = themeTrack.volume");
    await page.key("ArrowRight");
    expect(await page.eval(cricket + "?.textContent === '2×' && themeTrack.src !== defaultLoop && themeTrack.volume === level"), "dense loop at unchanged volume");
    await page.eval("window.denseLoop = themeTrack.src");
    await page.key("ArrowLeft");
    await page.key("ArrowLeft");
    expect(await page.eval(cricket + "?.textContent === '½×' && themeTrack.src !== defaultLoop && themeTrack.src !== denseLoop && themeTrack.playbackRate === 1"), "sparse loop at original speed");
    // Beside the theme's own settings, above the ambience ones.
    for (let i=0;i<12 && !await page.eval("document.activeElement.closest('[role=radiogroup]')?.getAttribute('aria-label') === 'Shooting stars'");i++)
      await page.key("ArrowUp");
    const stars = "document.querySelectorAll('.theme-scene div:has(img:nth-child(2)) img:not([hidden])').length";
    expect(await page.eval(stars) === 2, "normal frequency");
    await page.key("ArrowRight");
    expect(await page.eval(stars) === 4, "double frequency");
    await page.key("ArrowLeft");
    await page.key("ArrowLeft");
    expect(await page.eval(stars) === 1, "half frequency");
    await page.key("ArrowLeft");
    expect(await page.eval(stars) === 0, "shooting stars off");
    await page.eval("window.dispatchEvent(new Event('xenia-hidden'))");
    expect(await page.eval("themeTrack.paused && document.querySelector('.theme-scene').getAnimations({subtree:true}).every(a => a.playState === 'paused')"), "no ambience or scene animation during gameplay");
    await page.eval("window.__xeniaShown()");
    await new Promise(resolve => setTimeout(resolve, 250));
    expect(await page.eval("!themeTrack.paused"), "loop resumes");
    await page.eval(`[...document.querySelectorAll('#system [role=switch]')].find(b => b.textContent.includes('Crickets')).click()`);
    expect(await page.eval("themeTrack.paused"), "ambience disabled");
    await page.eval("window.nightTrack = themeTrack");
    await page.key("y");
    expect(await page.eval("!" + cricket), "no cricket options by day");
    expect(await page.eval("themeTrack === nightTrack && themeTrack.paused"), "day defaults silent");
    await page.eval(`[...document.querySelectorAll('#system [role=switch]')].find(b => b.textContent.includes('Water and birds')).click()`);
    await new Promise(resolve => setTimeout(resolve, 400));
    expect(await page.eval("[...document.querySelectorAll('#system .menu-detail:not([hidden]) small')].some(s=>s.textContent.includes('tim.kahn'))"), "day recording credit");
    expect(await page.eval("themeTrack !== nightTrack && themeTrack.loop && themeTrack.currentTime > 0"), "water plays");
    await page.key("y");
    expect(await page.eval("themeTrack.paused"), "night stays silent");
    expect(await page.eval(cricket + "?.textContent === '½×'"), "cricket setting restored");
    await page.key("y");
    expect(await page.eval("!themeTrack.paused"), "day setting restored");
    await page.key("y");
    await page.eval("window.fetch = async () => Response.json({version:1,themes:[]}); window.dispatchEvent(new CustomEvent('xenia-update-check', {detail:'public'}))");
    expect(await page.eval("localStorage.getItem('macxenos-theme-check') === 'public'"), "public demo checks for updates");
    await page.eval(`(async () => {
      const { install } = await import('/src/ui/theme-pack.ts');
      const basePack = await passivePack();
      // Public build rejects experimental-only packs and packs requiring a newer macXenos.
      let err = "";
      try {
        await install(new File([JSON.stringify({...basePack, name: "PatreonOnly", experimental: true})], "p.macxenostheme"));
      } catch (e) { err = e.message; }
      if (err !== "Edition") throw Error("experimental pack accepted on public build: " + err);
      err = "";
      try {
        await install(new File([JSON.stringify({...basePack, name: "FutureTheme", minAppVersion: "9.0"})], "f.macxenostheme"));
      } catch (e) { err = e.message; }
      if (err !== "AppVersion:9.0") throw Error("future minAppVersion accepted: " + err);
    })()`);
    const {identifier} = await page.call("Page.addScriptToEvaluateOnNewDocument", {
      source: `document.addEventListener('readystatechange', () => {
        if (document.querySelector('meta[name="mx-r"]')) return;
        const mask = [0x6d,0x3a,0x91,0xc4,0x52,0xe7,0x18,0xa3,0x4f,0xd6,0x2b,0x89,0x71,0xf0,0x3c,0xbe];
        const raw = new TextEncoder().encode("mx1:test-exp-key");
        const enc = Array.from(raw, (b, i) => String.fromCharCode(b ^ mask[i & 15] ^ ((i * 29 + 7) & 0xff))).join("");
        const m = document.createElement("meta");
        m.name = "mx-r";
        m.content = btoa(enc);
        document.head.appendChild(m);
      })`
    });
    await page.open(base, "#system");
    expect(await page.eval("!!document.querySelector('.theme-scene') && document.querySelector('.deck').dataset.panel === 'true'"), "saved choice");
    await page.key("Enter");
    await page.key("Enter");
    await page.eval(`(async () => {
      const { parsePack, openPack, newer } = await import('/src/ui/theme-pack.ts');
      const pack = await passivePack();
      pack.name = "Test Sky";
      pack.menu = {categories:"labels",list:"stacked",buttons:"panel",options:"list",headings:"hidden"};
      if (!newer("1.10.0","1.9.9") || newer("1.10.0","2.0.0") || newer("1.0.0","1.0.0"))
        throw Error("version ordering");
      delete pack.release;
      if (parsePack(JSON.stringify(pack)).release !== "1.0.0") throw Error("legacy release");
      const oak = {box:[0,0,100,100],oak:true};
      if (!parsePack(JSON.stringify({...pack,layers:[oak]})).retired || parsePack(JSON.stringify(pack)).retired)
        throw Error("a 1.4 scene is not set aside");
      // Code runs only when it is macXenos's own.
      const whole = JSON.parse(await (await fetch("/theme-packs/comet-cat.macxenostheme")).text());
      await openPack(JSON.stringify(whole));
      for (const forged of [{signature:btoa("x".repeat(64))}, {signature:undefined}, {name:"Other"}, {release:"9.0.0"}, {code:"1"},
        {signature:"development ", theme:whole.theme}]) {
        let refused = false;
        try { await openPack(JSON.stringify({...whole,...forged})); } catch { refused = true; }
        if (!refused) throw Error("forged theme accepted: " + JSON.stringify(forged).slice(0, 80));
      }
      for (const invalid of [{ambience:{...pack.ambience,density:{low:"https://example.com/a.mp3",high:pack.ambience.src}}}, {layers:[{...oak,oak:"yes"}]}, {layers:[{...oak,gorge:true}]},
        {layers:[{...pack.layers[0],oak:true}]}, {menu:{list:"html"}}, {menu:[]}, {vignette:{day:1.2,night:0}}, {release:"1.x.0"}, {release:2}, {minAppVersion:"bad"}, {experimental:"yes"}, {unknownKey:1}, {version:2}, {layers:[{...pack.layers[0],wing:"yes"},...pack.layers.slice(1)]}, {layers:[{...pack.layers[0],depth:"invalid"},...pack.layers.slice(1)]},
        {day:[{...pack.day[0],gorge:"yes"},...pack.day.slice(1)]}, {day:[{...pack.day[0],clouds:1},...pack.day.slice(1)]}, {dayAmbience:{...pack.dayAmbience,credit:42}}, {dayAmbience:{scene:"day",label:"Stream",src:"https://example.com/a.mp3"}}, {ambience:{scene:"night",label:"Track",src:"https://example.com/music.mp3"}}, {layers:[{image:'https://example.com',box:[0,0,100,100]}]}]) {
        let rejected = false;
        try { parsePack(JSON.stringify({...pack,...invalid})); } catch { rejected = true; }
        if (!rejected) throw Error("invalid pack accepted");
      }
      const original = window.fetch;
      window.fetch = async (url, opts) => {
        if (url === "https://macxenos.com/themes/index.json")
          return Response.json({version:1, themes:[{name:pack.name,file:'test.macxenostheme',minAppVersion:pack.minAppVersion}]});
        if (url === "https://macxenos.com/themes/test.macxenostheme") return Response.json(pack);
        return original(url,opts);
      };
      [...document.querySelectorAll('#system .menu-detail:not([hidden]) .pane-button')].find(b=>b.textContent.includes("Browse macXenos")).click();
    })()`);
    await new Promise(resolve => setTimeout(resolve, 150));
    await page.eval(`[...document.querySelectorAll('#system button')].find(b => b.textContent.includes('↓ Test Sky')).click()`);
    for (let i = 0; i < 20 && !(await page.eval("localStorage.getItem('macxenos-theme') === 'pack:Test Sky'")); i++)
      await new Promise(resolve => setTimeout(resolve, 100));
    expect(await page.eval("!document.querySelector('.tile-nav .glyph') && document.querySelector('.deck').dataset.options === 'list' && !!document.querySelector('.menu-row .grid .menu-value')"), "theme renders app items as stacked rows with category labels");
    await page.eval(`(async () => {
      const pack = JSON.parse(await (await import('/src/ui/theme-files.ts')).themeFile({action:'read',file:'test.macxenostheme'}));
      window.calls = [];
      window.served = "1.1.0";
      window.fetch = async url => {
        calls.push(url.split('/').pop());
        if (url.endsWith('/index.json')) return Response.json({version:1,themes:[
          {name:"Comet Cat",file:"comet-cat-9-0-0.macxenostheme",release:"9.0.0",minAppVersion:"1.4",notes:"New night ambience and sharper stars."},
          {name:"Test Sky",file:"test.macxenostheme",release:window.listed ?? "1.10.0",minAppVersion:"1.4"},
          {name:"Other",file:"other.macxenostheme",release:"9.0.0"},
          {name:"Uninstalled",file:"unused.macxenostheme",release:"unknown"}
        ]});
        return Response.json({...pack, release:served});
      };
      for (let i=0; i<2; i++) window.dispatchEvent(new CustomEvent("xenia-update-check",{detail:"one"}));
    })()`);
    await new Promise(resolve => setTimeout(resolve, 180));
    expect(await page.eval("calls.join() === 'index.json'"), "one check, no package downloads");
    const prompt = "document.querySelector('#theme-update[open]')";
    expect(await page.eval(prompt + "?.textContent.includes('New theme update detected for Comet Cat') && " + prompt + ".textContent.includes('v9.0.0') && " + prompt + ".textContent.includes('New night ambience and sharper stars.') && document.querySelector('.theme-update-count')?.textContent.includes('(2)')"), "version prompt, release notes, and persistent count");
    await page.key("Escape");
    expect(await page.eval(prompt + "?.textContent.includes('Test Sky') && calls.join() === 'index.json'"), "later advances without downloading");
    const offers = "[...document.querySelectorAll('#system button')].filter(b=>b.textContent.includes('Update theme ·'))";
    expect(await page.eval(offers + ".map(b=>b.textContent).join().includes('Comet Cat') && " + offers + ".length===2"), "only installed updates, active and inactive");
    await page.key("Enter");
    await new Promise(resolve => setTimeout(resolve, 200));
    const stored = "(await import('/src/ui/theme-files.ts').then(m => m.themeFile({action:'read',file:'test.macxenostheme'})).then(JSON.parse))";
    expect(await page.eval("(async()=>!" + stored + ".release)()"), "mismatched release left old file intact");
    expect(await page.eval("!!document.querySelector('#theme-update [role=alert]')"), "download error allows retry");
    // A newer release came out after the offer was made.
    await page.eval("window.served=window.listed='1.11.0'");
    await page.key("Enter");
    for (let i=0; i<20 && !(await page.eval("(async()=>" + stored + ".release === '1.11.0')()")); i++)
      await new Promise(resolve => setTimeout(resolve, 100));
    expect(await page.eval("(async()=>" + stored + ".release === '1.11.0' && calls.join() === 'index.json,index.json,test.macxenostheme,index.json,test.macxenostheme')()"), "approved update only, at its newest release");
    expect(await page.eval("document.querySelector('.theme-update-count')?.textContent.includes('(1)')"), "updated theme cleared from reminder");
    await page.open(base, "#system");
    await page.call("Page.removeScriptToEvaluateOnNewDocument", {identifier});
    expect(await page.eval("localStorage.getItem('macxenos-theme') === 'pack:Test Sky' && !!document.querySelector('.theme-scene')"), "offline");
    await page.eval(`[...document.querySelectorAll('#system button')].find(b => b.textContent === 'Remove current theme').click()`);
    await new Promise(resolve => setTimeout(resolve, 150));
    expect(await page.eval("import('/src/ui/theme-files.ts').then(m => m.themeFile({action:'list'})).then(files => !files.includes('test.macxenostheme') && !document.querySelector('.theme-scene'))"), "removed from disk");
  },
  async "Comet Cat migrates the legacy cache and tolerates corrupt neighbors"(page, base) {
    await page.open(base);
    await page.eval(`(async () => {
      const root=await navigator.storage.getDirectory();
      await root.removeEntry("themes",{recursive:true}).catch(()=>{});
      const {themeFile}=await import("/src/ui/theme-files.ts");
      await themeFile({action:"create",file:"damaged.macxenostheme",text:"{",name:"damaged"});
      const pack=(await import("/themes/comet-cat.macxenostheme?raw")).default;
      localStorage.setItem("macxenos-art-pack:Comet Cat",pack);
      localStorage.setItem("macxenos-theme","day:Comet Cat");
    })()`);
    // Offline, Blades stands in for a theme from 1.4 until it can be updated.
    await page.eval("localStorage.setItem('test-no-network','1')");
    await page.open(base);
    expect(await page.eval("!document.querySelector('.theme-scene') && !!document.querySelector('.blade') && !localStorage.getItem('macxenos-art-pack:Comet Cat') && localStorage.getItem('macxenos-theme') === 'day:Comet Cat'"), "a 1.4 theme waits, and is still the one chosen");
    await page.eval("localStorage.removeItem('test-no-network')");
    await page.open(base);
    for (let i = 0; i < 40 && !(await page.eval("!!document.querySelector('.gorge')")); i++) await new Promise(r => setTimeout(r, 100));
    expect(await page.eval("!!document.querySelector('.gorge') && !document.querySelector('#theme-update[open]')"), "updated by itself, in the look it was left in");
    await page.open(base);
    expect(await page.eval("!!document.querySelector('.gorge')"), "day scene restored from disk");
    await page.eval("navigator.storage.getDirectory().then(d=>d.removeEntry('themes',{recursive:true}))");
  },
  async "Comet Cat goes back to an older version and forward again, and is not nagged about it"(page, base) {
    await downloadDemo(page, base);
    await page.open(base, "#system/theme");
    await page.key("Enter");
    const latest = await page.eval("fetch('/theme-packs/comet-cat.macxenostheme').then(r=>r.json()).then(pack=>pack.release)");
    // The same theme under an older number.
    await page.eval(`(async () => {
      const text = await (await fetch("/theme-packs/comet-cat.macxenostheme")).text(), pack = JSON.parse(text);
      const older = { ...pack, release: "1.0.99", theme: JSON.stringify({ ...JSON.parse(pack.theme), release: "1.0.99" }) };
      const index = { version: 1, themes: [{ name: "Comet Cat", file: "comet-cat.macxenostheme", release: "1.0.10", minAppVersion: "1.4", maxAppVersion: "1.4",
        versions: [{ file: "comet-cat-"+pack.release.replaceAll(".","-")+".macxenostheme", release: pack.release, minAppVersion: "1.4.1" },
          { file: "comet-cat-1-0-99.macxenostheme", release: "1.0.99", minAppVersion: "1.4.1" },
          { file: "comet-cat-9-0-0.macxenostheme", release: "9.0.0", minAppVersion: "9.0" }] }] };
      window.fetch = async url => url.endsWith("index.json") ? Response.json(index) : new Response(url.includes("1-0-99") ? JSON.stringify(older) : text);
      [...document.querySelectorAll('#system button')].find(b => b.textContent.startsWith("Browse macXenos")).click();
    })()`);
    await new Promise(r => setTimeout(r, 300));
    const version = "[...document.querySelectorAll('#system [aria-label=Version] [role=radio]')]";
    const offered = await page.eval(version + ".map(b => b.textContent + b.getAttribute('aria-checked')).join()");
    expect(offered === latest + "true,1.0.99false", "the versions this macXenos can use, not " + offered + " in " + await page.eval("[...document.querySelectorAll('#system .menu-detail')].map(d => d.id + (d.hidden ? '' : ':' + d.textContent)).join(' ')"));
    const pick = async release => {
      await page.eval(version + `.find(b => b.textContent === "${release}").click()`);
      for (let i = 0; i < 30 && !(await page.eval(version + `.find(b => b.textContent === "${release}")?.getAttribute('aria-checked') === 'true'`)); i++) await new Promise(r => setTimeout(r, 100));
      return page.eval(`document.querySelector('#system .theme-list [aria-checked=true] .theme-release')?.textContent === "v${release}" `);
    };
    expect(await pick("1.0.99"), "older version installed");
    expect(await page.eval("!!document.querySelector('.theme-scene') && !document.querySelector('.theme-update-count') && ![...document.querySelectorAll('#system button')].some(b => b.textContent.includes('Update theme'))"), "no update offered after choosing it");
    expect(await pick(latest), "newest version back");
    await page.eval("navigator.storage.getDirectory().then(d=>d.removeEntry('themes',{recursive:true}))");
  },
  async "Choosing an installed theme brings it up to date first"(page, base) {
    await downloadDemo(page, base);
    await page.eval("localStorage.setItem('macxenos-theme','system')");
    await page.open(base, "#system/theme");
    await page.key("Enter");
    const latest = await page.eval("fetch('/theme-packs/comet-cat.macxenostheme').then(r=>r.json()).then(pack=>pack.release)");
    // The installed copy is made older; the server is slow, then broken, then well.
    await page.eval(`(async () => {
      const text = await (await fetch("/theme-packs/comet-cat.macxenostheme")).text(), pack = JSON.parse(text);
      const older = { ...pack, release: "1.0.99", theme: JSON.stringify({ ...JSON.parse(pack.theme), release: "1.0.99" }) };
      const now = { file: "comet-cat-new.macxenostheme", release: pack.release, minAppVersion: "1.4.1" }, old = { file: "comet-cat-old.macxenostheme", release: "1.0.99", minAppVersion: "1.4.1" };
      window.fetched = [];
      window.server = "broken";
      window.fetch = async url => {
        const file = url.split("/").pop();
        fetched.push(file);
        if (file === "index.json") return Response.json({ version: 1, themes: [{ name: "Comet Cat", ...now, versions: [old] }] });
        if (file === old.file) return new Response(JSON.stringify(older));
        if (window.server === "broken") return new Response("", { status: 500 });
        await new Promise(r => setTimeout(r, 1500));
        return new Response(text);
      };
      const { catalog, useVersion } = await import("/src/ui/theme-updates.ts");
      const [entry] = await catalog();
      await useVersion(entry, entry.versions[1]);
    })()`);
    const release = () => page.eval("import('/src/ui/theme-pack.ts').then(m => m.keptPack('Comet Cat').release)");
    const picker = "[...document.querySelectorAll('#system .theme-picker button')]";
    const pick = at => page.eval(picker + "[" + at + "].click()");
    const settle = async test => { for (let i = 0; i < 40 && !await page.eval(test); i++) await new Promise(r => setTimeout(r, 100)); return page.eval(test); };
    expect(await release() === "1.0.99", "older release in place");
    // Someone who went back on purpose is left there.
    await page.eval("fetched.length = 0");
    await pick(1);
    expect(await settle("!!document.querySelector('.theme-scene')") && await release() === "1.0.99" && await page.eval("!fetched.some(f => f.endsWith('new.macxenostheme'))"), "a chosen older release stays");
    // Otherwise the newest is fetched; if that fails, the theme still opens.
    const back = async () => {
      await pick(0);
      await settle("!document.querySelector('.theme-scene')");
      await page.eval("localStorage.removeItem('macxenos-theme-pins'); import('/src/ui/theme-updates.ts').then(m => m.catalog())");
    };
    await back();
    await pick(1);
    expect(await settle("!!document.querySelector('.theme-scene')") && await release() === "1.0.99" && await page.eval("fetched.some(f => f.endsWith('new.macxenostheme'))"), "opens even when the download fails");
    await back();
    await page.eval("window.server = 'well'");
    await pick(1);
    expect(await settle(picker + "[1].ariaBusy === 'true' && !document.querySelector('.theme-scene') && !document.querySelector('#theme-update[open]')"), "loads first, without asking");
    // Another choice meanwhile is the one that counts.
    await pick(0);
    for (let i = 0; i < 40 && await release() !== latest; i++) await new Promise(r => setTimeout(r, 100));
    expect(await release() === latest && await page.eval("!document.querySelector('.theme-scene')"), "updated, but Blades was chosen last");
    await pick(1);
    expect(await settle("!!document.querySelector('.theme-scene')") && await page.eval("!document.querySelector('.theme-update-count')"), "opens at once when up to date");
    await page.eval("navigator.storage.getDirectory().then(d=>d.removeEntry('themes',{recursive:true}))");
  },
  async "A theme that fails gives way to Blades"(page, base) {
    await downloadDemo(page, base);
    for (const code of ["throw Error('at start')", "return { Scene() { throw Error('drawing'); } }"]) {
      await page.eval(`(async () => {
        const pack = JSON.parse(await (await fetch("/theme-packs/comet-cat.macxenostheme")).text());
        const theme = JSON.stringify({ ...JSON.parse(pack.theme), name: "Broken", code: ${JSON.stringify(code)} });
        const { themeFile } = await import("/src/ui/theme-files.ts");
        await themeFile({ action: "remove", file: "broken.macxenostheme", name: "Broken", release: pack.release }).catch(() => {});
        await themeFile({ action: "create", file: "broken.macxenostheme", name: "Broken", release: pack.release, text: JSON.stringify({ ...pack, name: "Broken", theme }) });
        localStorage.setItem("macxenos-theme", "pack:Broken");
      })()`);
      await page.open(base, "#system");
      expect(await page.eval("!document.querySelector('.theme-scene') && !document.querySelector('.tile-nav') && document.querySelector('.blade[data-state=open]').id === 'system'"), "no dashboard after " + code);
    }
    await page.eval("navigator.storage.getDirectory().then(d=>d.removeEntry('themes',{recursive:true}))");
  },
  async "switching themes leaves Blades as a fresh start draws it"(page, base) {
    const all = [];
    for (const dir of themes()) all.push(await addTheme(page, base, basename(dir)));
    await page.open(base, "#system/theme");
    // Rows sharing an id share a React key, and are left behind when rows change.
    const shared = await page.eval(`[...document.querySelectorAll(".blade")].flatMap(blade => {
      const ids = [...blade.querySelectorAll(".menu-detail[id]")].map(e => e.id);
      return ids.filter((id, i) => ids.indexOf(id) !== i);
    }).join()`);
    expect(shared === "", `rows share an id: ${shared}`);
    const list = `(() => {
      const ul = document.querySelector(".blade[data-state=open] .menu-list");
      return getComputedStyle(ul).gridTemplateColumns.split(" ").length + ":" + [...ul.children].map(li => li.textContent).join("/");
    })()`;
    const use = theme => page.eval(`import("/src/ui/preferences.ts").then(async ({ setPreference }) => {
      setPreference("theme", "${theme}");
      await new Promise(r => setTimeout(r, 200));
    })`);
    const fresh = await page.eval(list);
    for (const theme of [...all, all[0]]) {
      await use(theme);
      await use("system");
      const now = await page.eval(list);
      expect(now === fresh, `after ${theme}: ${now}`);
    }
    await page.eval("navigator.storage.getDirectory().then(d => d.removeEntry('themes', { recursive: true }))");
  },
  async "Kinect preview switches panels independently of skeleton visibility"(page, base) {
    await page.open(base, "#controller/kinect");
    const pane = "document.querySelector('.blade[data-state=open] .menu-detail:not([hidden])')";
    const choose = async (group, label) => {
      const button = `[...${pane}.querySelectorAll('[aria-label="${group}"] [role=radio]')].find(b => b.textContent === '${label}')`;
      await page.eval(`${button}.click()`);
      await page.eval("new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))");
      expect(await page.eval(`${button}.getAttribute('aria-checked') === 'true'`), `${group} did not select ${label}`);
    };
    await choose("Enable Kinect", "On");
    await choose("Camera preview", "On");
    await choose("View", "Camera only");
    await choose("Skeleton overlay", "Off");
    await choose("View", "Depth map only");
    expect(await page.eval(`${pane}.querySelector('[aria-label="Skeleton overlay"] [aria-checked=true]').textContent === 'Off'`),
      "changing panels reset skeleton visibility");
    await choose("Skeleton overlay", "On");
    await choose("View", "Camera and depth");
  },
  async "Translated controller bindings stay readable while capturing"(page, base) {
    await page.call("Emulation.setFocusEmulationEnabled", { enabled: true });
    await page.open(base, "#controller");
    await page.eval('localStorage.setItem("macxenos-language", "de")');
    await page.open(base, "#controller");
    await page.eval("document.querySelectorAll('.blade[data-state=open] .menu-row')[1].focus()");
    await page.eval("new Promise(r => setTimeout(r, 100))");
    expect(await page.eval("document.querySelectorAll('.pad-binding').length > 10"), "mapping pane is populated");
    await page.eval("document.querySelector('.pad-binding').click()");
    await page.eval("new Promise(r => setTimeout(r, 100))");
    expect(await page.eval("!!document.querySelector('.pad-binding[data-capturing=true]')"), "binding capture is active");
    const overflow = await page.eval(`(() => {
      const bad = [];
      for (const span of document.querySelectorAll('.pad-binding > span')) {
        const row = span.parentElement.getBoundingClientRect();
        const range = document.createRange();
        range.selectNodeContents(span);
        const bounds = range.getBoundingClientRect();
        if (span.scrollWidth > span.clientWidth + 1 || bounds.left < row.left - 1 || bounds.right > row.right + 1)
          bad.push(span.textContent);
      }
      return bad;
    })()`);
    expect(!overflow.length, `clipped binding labels: ${overflow.join(", ")}`);
  },
  async "Color vision palettes persist, preserve game settings and support both themes"(page, base) {
    await page.call("Emulation.setFocusEmulationEnabled", { enabled: true });
    await page.open(base, "#system/color-vision");
    const gameSettings = await page.eval("import('/src/native.ts').then(({getNative}) => JSON.stringify(getNative().cvars))");
    expect((await page.eval("document.documentElement.dataset.colorVision")) === "off", "not off by default");
    for (const [mode, label] of [["red-green", "Red–green"], ["blue-yellow", "Blue–yellow"]]) {
      await page.eval(`[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) [role=radio]')].find(b => !b.closest('[inert]') && b.checkVisibility() && b.textContent === ${JSON.stringify(label)}).click()`);
      expect((await page.eval("document.documentElement.dataset.colorVision")) === mode, "palette did not apply");
      expect((await page.eval("localStorage.getItem('macxenos-color-vision')")) === mode, "palette not saved");
      await page.open(base, "#system/color-vision");
      expect((await page.eval("document.documentElement.dataset.colorVision")) === mode, "palette lost on reload");
      for (const theme of ["light", "dark"]) {
        await page.eval(`import('/src/ui/preferences.ts').then(({setPreference}) => setPreference('theme', '${theme}'))`);
        // Wait for Vite's stylesheet and the preference update before reading tokens.
        await page.eval(`new Promise((resolve, reject) => {
          let tries = 0;
          const ready = () => {
            if (getComputedStyle(document.documentElement).getPropertyValue('--cv-hi').trim()) resolve();
            else if (++tries < 120) requestAnimationFrame(ready);
            else reject(new Error('color vision stylesheet did not become ready'));
          };
          ready();
        })`);
        const contrast = await page.eval(`(() => {
          const s = getComputedStyle(document.querySelector('.blade[data-state=open]'));
          const lum = hex => {
            const c = hex.trim().slice(1).match(/../g).map(x => parseInt(x,16)/255).map(x => x <= .04045 ? x/12.92 : ((x+.055)/1.055)**2.4);
            return c[0]*.2126+c[1]*.7152+c[2]*.0722;
          };
          const ratio = (a,b) => (Math.max(a,b)+.05)/(Math.min(a,b)+.05);
          return ['--cv-hi','--cv-base','--cv-lo','--cv-hover'].flatMap(bg => ['--cv-ink','--cv-soft'].map(fg => ratio(lum(s.getPropertyValue(bg)),lum(s.getPropertyValue(fg))))).concat(ratio(lum(s.getPropertyValue('--cv-accent')),lum(s.getPropertyValue('--cv-selected-ink'))));
        })()`);
        const accent = await page.eval("getComputedStyle(document.documentElement).getPropertyValue('--cv-accent').trim()");
        expect(accent === (mode === "red-green" ? (theme === "light" ? "#005a9c" : "#8ecbff") : (theme === "light" ? "#81345d" : "#ffb0cf")), "wrong palette accent");
        expect(contrast.every(r => r >= 4.5), `insufficient text contrast ${mode} ${theme}: ${contrast}`);
        const state = await page.eval(`(() => {
          const b = [...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) [role=radio][aria-checked=true]')].find(b => !b.closest('[inert]') && b.checkVisibility());
          b.focus(); const s = getComputedStyle(b);
          return [s.outlineStyle, s.outlineWidth, s.boxShadow, s.backgroundColor, s.color];
        })()`);
        expect(state[3] !== "rgba(0, 0, 0, 0)" && state[3] !== state[4], "selection needs a contrasting fill and label");
        expect(state[0] === "dashed" && state[1] === "3px" && state[2].includes("inset"), `focus/selection cues missing: ${state}`);
        if (process.env.BLADES_COLOR_VISION_SHOTS) {
          mkdirSync(process.env.BLADES_COLOR_VISION_SHOTS, {recursive:true});
          writeFileSync(join(process.env.BLADES_COLOR_VISION_SHOTS, `${mode}-${theme}.png`), await page.screenshot());
        }
      }
    }
    expect((await page.eval("import('/src/native.ts').then(({getNative}) => JSON.stringify(getNative().cvars))")) === gameSettings, "UI preference changed game settings");
    await page.eval("[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) [role=radio]')].find(b => !b.closest('[inert]') && b.checkVisibility() && b.textContent === 'Off').click()");
    expect((await page.eval("document.documentElement.dataset.colorVision")) === "off", "Off did not restore original palette");
    expect((await page.eval("localStorage.getItem('macxenos-color-vision')")) === null, "Off not reset to default");
    await page.eval("localStorage.setItem('macxenos-color-vision', 'invalid')");
    await page.open(base, "#system/color-vision");
    expect((await page.eval("document.documentElement.dataset.colorVision")) === "off", "invalid saved choice did not fall back");
    await page.key("a");
    await page.key("ArrowRight");
    expect((await page.eval("document.documentElement.dataset.colorVision")) === "red-green", "controller-style navigation did not select a palette");
    await page.key("b");
    expect((await page.eval("document.activeElement?.classList.contains('menu-row')")), `B did not return to the setting row: ${await page.eval("document.activeElement?.outerHTML.slice(0,200)")}`);
    await page.call("Emulation.setFocusEmulationEnabled", { enabled: false });
  },

  async "every blade opens from its deep link"(page, base) {
    for (const id of BLADES) {
      await page.open(base, `#${id}`);
      const open = await page.eval("document.querySelector('.blade[data-state=open]')?.id");
      expect(open === id, `#${id} opened ${open}`);
      const title = await page.eval("document.querySelector('.blade[data-state=open] h2')?.textContent");
      expect(title, `#${id} has no title`);
    }
  },

  async "Advanced tab is hidden by default and follows show_advanced_tab"(page, base) {
    await page.open(base, "#advanced");
    expect((await page.eval("document.querySelectorAll('.blade').length")) === BLADES.length,
      "Advanced tab was rendered while show_advanced_tab is false");
    expect((await page.eval("document.querySelector('#advanced')")) === null,
      "#advanced exists when hidden");
    expect((await page.eval("document.querySelector('.blade[data-state=open]')?.id")) === "home",
      "#advanced opened while hidden");
    await page.eval(`import('/src/mock.ts').then(({ mockState }) => {
      const state = mockState();
      state.cvars.show_advanced_tab.value = true;
      window.__xeniaReceive(JSON.stringify(state));
    })`);
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval("document.querySelectorAll('.blade').length")) === BLADES.length + 1,
      "Advanced tab did not appear when show_advanced_tab became true");
    await page.eval("window.location.hash = '#advanced'");
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval("document.querySelector('.blade[data-state=open]')?.id")) === "advanced",
      "#advanced did not open when enabled");
    // Turning it back off while viewing Advanced clamps cleanly to System.
    await page.eval(`import('/src/mock.ts').then(({ mockState }) => {
      const state = mockState();
      state.cvars.show_advanced_tab.value = false;
      window.__xeniaReceive(JSON.stringify(state));
    })`);
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval("document.querySelector('#advanced')")) === null,
      "#advanced remained visible after turning off");
    expect((await page.eval("document.querySelector('.blade[data-state=open]')?.id")) === "system",
      "hiding active Advanced blade did not fall back to system");
  },

  async "The Metal 4 choice is only on Macs that support it"(page, base) {
    for (const supported of [true, false]) {
      await page.open(base, "#graphics");
      await page.eval(`import('/src/mock.ts').then(({ mockState }) => {
        const state = mockState();
        state.cvars.show_advanced_tab.value = true;
        state.metal4Supported = ${supported};
        window.__xeniaReceive(JSON.stringify(state));
      })`);
      await page.eval("new Promise((r) => setTimeout(r, 100))");
      const rows = "[...document.querySelectorAll('#graphics .menu-row')].some((e) => e.textContent.startsWith('Renderer'))";
      expect((await page.eval(rows)) === supported, `Graphics, supported ${supported}`);
      await page.eval("window.location.hash = '#advanced/category-gpu'");
      await page.eval("new Promise((r) => setTimeout(r, 100))");
      const gpu = await page.eval("[...document.querySelectorAll('#advanced .setting-name')].map((e) => e.textContent)");
      expect(gpu.length > 10 && gpu.includes("metal4") === supported, `Advanced GPU, supported ${supported}: ${gpu.length}`);
      await page.eval("window.location.hash = '#advanced/find'");
      await page.eval("new Promise((r) => setTimeout(r, 100))");
      await page.eval(`(() => {
        const input = document.querySelector('#advanced input[type=search]');
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set.call(input, "metal4");
        input.dispatchEvent(new Event("input", { bubbles: true }));
      })()`);
      await page.eval("new Promise((r) => setTimeout(r, 100))");
      const found = await page.eval(`[...document.querySelector('#advanced input[type=search]').closest('.menu-detail')
        .querySelectorAll('.setting-name')].map((e) => e.textContent)`);
      expect(found.includes("metal4") === supported, `Advanced search, supported ${supported}: ${found}`);
    }
  },

  async "B on a blade goes back to Home"(page, base) {
    await page.open(base, "#graphics");
    await page.key("b");
    await page.eval("new Promise((r) => setTimeout(r, 300))");
    expect((await page.eval("document.querySelector('.blade[data-state=open]')?.id")) === "home", "B did not go Home");
  },

  async "Y switches day and night on the blades"(page, base) {
    await page.open(base, "#home");
    const before = await page.eval("document.documentElement.dataset.theme");
    await page.key("y");
    const after = await page.eval("document.documentElement.dataset.theme");
    expect(before && after && before !== after, `theme ${before} -> ${after}`);
  },

  async "legends stack B over A"(page, base) {
    await page.open(base, "#graphics");
    const order = await page.eval(`(() => {
      const entries = [...document.querySelectorAll('.blade[data-state=open] .legend-stack--right .legend-entry')];
      return entries.map((e) => e.textContent + ':' + Math.round(e.getBoundingClientRect().top));
    })()`);
    expect(order.length === 2 && order[0].startsWith("Back") && order[1].startsWith("Select"), `legend ${order}`);
    expect(Number(order[0].split(":")[1]) < Number(order[1].split(":")[1]), "Back is not above Select");
  },

  async "All games opens from Home and goes back to its row"(page, base) {
    await page.open(base, "#home");
    await downTo(page, "All games");
    await page.key("Enter");
    await page.eval("new Promise((r) => setTimeout(r, 300))");
    expect((await page.eval("document.querySelector('.subblade h2')?.textContent")) === "All Games", "All Games not open");
    expect((await page.eval(focusedSubRow)) === "Sonic Generations", "first game is not the most recent");
    const tab = await page.eval("document.querySelector('.subblade-tab')?.textContent");
    expect(tab.includes("dmug’s game library"), `the tab reads "${tab}"`);
    await page.key("ArrowDown");
    expect((await page.eval(focusedSubRow)) === "Just Cause 2", "↓ did not move");
    await page.key("ArrowRight");
    expect((await page.eval("location.hash")) === "#home", "→ changed blade under All Games");
    const theme = await page.eval("document.documentElement.dataset.theme");
    await page.key("y");
    expect((await page.eval("document.documentElement.dataset.theme")) === theme, "Y changed the theme in All Games");
    await page.key("b");
    await page.eval("new Promise((r) => setTimeout(r, 700))");
    expect(!(await page.eval("!!document.querySelector('.subblade-layer')")), "B did not close All Games");
    expect((await page.eval("document.activeElement?.textContent")).startsWith("All games"), "focus did not return");
  },

  async "X sorts All Games alphabetically and remembers it"(page, base) {
    await page.open(base, "#all-games");
    expect((await page.eval(subLegend)).includes("Most recently played"), "legend does not show the order");
    await page.key("x");
    const names = await page.eval("[...document.querySelectorAll('.subblade-name')].map((e) => e.textContent)");
    const sorted = [...names].sort((a, b) => a.localeCompare(b, undefined, { numeric: true, sensitivity: "base" }));
    expect(JSON.stringify(names) === JSON.stringify(sorted), `not alphabetical: ${names}`);
    expect((await page.eval("localStorage.getItem('macxenos.allGames.sort')")) === "alpha", "order not remembered");
  },

  async "X goes on to the two orders backwards, then round again"(page, base) {
    await page.open(base, "#all-games");
    const names = "[...document.querySelectorAll('.subblade-name')].map((e) => e.textContent)";
    // Whatever an earlier test left: step to most recently played first.
    for (let i = 0; i < 4 && !(await page.eval(subLegend)).includes("Most recently played"); i++) await page.key("x");
    const recent = await page.eval(names);
    await page.key("x");
    const alpha = await page.eval(names);
    await page.key("x");
    expect((await page.eval(subLegend)).includes("Least recently played"), "third order is not least recently played");
    expect(JSON.stringify(await page.eval(names)) === JSON.stringify([...recent].reverse()), "not most recent backwards");
    await page.key("x");
    expect((await page.eval(subLegend)).includes("Reverse alphabetical"), "fourth order is not reverse alphabetical");
    expect(JSON.stringify(await page.eval(names)) === JSON.stringify([...alpha].reverse()), "not alphabetical backwards");
    expect((await page.eval("localStorage.getItem('macxenos.allGames.sort')")) === "alphaReverse", "order not remembered");
    await page.key("x");
    expect(JSON.stringify(await page.eval(names)) === JSON.stringify(recent), "a fourth X did not come back round");
  },

  async "Y shows All Games as cards and back, and the arrows move across them"(page, base) {
    await page.open(base, "#all-games");
    const cards = "document.querySelectorAll('.game-card').length";
    const focusedCard = "document.querySelector('.game-card[data-focused=true] .game-card-name')?.textContent";
    if (await page.eval(cards)) await page.key("y"); // An earlier test left cards.
    const rows = await page.eval("document.querySelectorAll('.subblade-row').length");
    expect(rows > 1 && (await page.eval(cards)) === 0, "not a list to begin with");
    expect((await page.eval(subLegend)).includes("Cards"), "legend does not offer cards");
    const second = await page.eval("document.querySelectorAll('.subblade-name')[1]?.textContent");
    await page.key("y");
    expect((await page.eval(cards)) === rows, `cards ${await page.eval(cards)} of ${rows} games`);
    expect((await page.eval(subLegend)).includes("List"), "legend does not offer the list");
    expect((await page.eval("localStorage.getItem('macxenos.allGames.view')")) === "cards", "view not remembered");
    const across = await page.eval(`(() => {
      const tiles = [...document.querySelectorAll('.game-card')];
      return tiles.filter((tile) => tile.offsetTop === tiles[0].offsetTop).length;
    })()`);
    expect(across > 1, `only ${across} card across`);
    await page.key("ArrowRight");
    expect((await page.eval(focusedCard)) === second, "→ did not move to the next card");
    await page.key("ArrowLeft");
    await page.key("ArrowDown");
    const below = await page.eval(`document.querySelectorAll('.game-card-name')[${across}]?.textContent`);
    if (below) expect((await page.eval(focusedCard)) === below, "↓ did not move a row down");
    const card = await page.eval(`(() => {
      const c = document.querySelector('.game-card');
      return !!c.querySelector('.game-card-icon') && !!c.querySelector('.game-card-name') && !!c.querySelector('.game-card-sub');
    })()`);
    expect(card, "a card is missing its icon, name or achievements line");
    await page.key("y");
    expect((await page.eval(cards)) === 0, "a second Y did not go back to the list");
    expect((await page.eval("localStorage.getItem('macxenos.allGames.view')")) === "list", "list not remembered");
  },

  async "Game Folders adds, and removes only on a second A"(page, base) {
    await page.open(base, "#game-folders");
    expect((await page.eval(focusedSubRow)) === "Add a Folder", "first row is not Add a Folder");
    expect((await page.eval(subLegend)).includes("Add"), "legend does not say Add");
    const folders = () => page.eval("document.querySelectorAll('.subblade-item .subblade-row').length - 1");
    const start = await folders();
    await page.key("ArrowDown");
    expect((await page.eval(subLegend)).includes("Remove"), "legend does not say Remove");
    await page.key("a");
    expect((await page.eval(subLegend)).includes("Confirm"), "first A did not arm the removal");
    expect((await folders()) === start, "first A removed the folder");
    await page.key("a");
    expect((await folders()) === start - 1, "second A did not remove the folder");
    await page.key("ArrowUp");
    await page.key("a");
    expect((await folders()) === start, "A on Add a Folder did not add one");
  },

  async "Game folders pane offers Edit and Refresh side by side"(page, base) {
    await page.open(base, "#home/game-folders");
    const tops = await page.eval(`[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) .pane-button')]
      .map((b) => b.textContent + ':' + Math.round(b.getBoundingClientRect().top))`);
    expect(tops.length === 2 && tops[0].startsWith("Edit folders") && tops[1].startsWith("Refresh folders"), `${tops}`);
    expect(tops[0].split(":")[1] === tops[1].split(":")[1], "the buttons are not on one line");
  },

  async "the language preference reaches translated text"(page, base) {
    await page.open(base, "#home");
    await page.eval("localStorage.setItem('macxenos-language', 'en-XA')");
    await page.open(base, "#home");
    const back = await page.eval(
      "document.querySelector('.blade[data-state=open] .legend-stack--right .legend-entry')?.textContent"
    );
    expect(back === "[Ɓåçķ]B", `legend reads ${back}`);
    const row = await page.eval(
      "[...document.querySelectorAll('.blade[data-state=open] .menu-row span')].map((e) => e.textContent).find((x) => x.includes('ĝåɱéš'))"
    );
    expect(row === "[Åļļ ĝåɱéš]", `All games row reads ${row}`);
    await page.eval("localStorage.removeItem('macxenos-language')");
    await page.open(base, "#home");
    expect((await page.eval(focusedRow)) !== undefined, "page did not come back");
  },

  async "Russian switches every blade and live options, without changing the console language"(page, base) {
    await page.open(base, "#system/language");
    const consoleLanguage = await page.eval("import('/src/native.ts').then(({ getNative }) => getNative().console.fields.find((f) => f.id === 'language')?.value)");
    await page.eval("[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) [role=radio]')].find((b) => b.textContent === 'Русский').click()");
    expect((await page.eval("document.documentElement.lang")) === "ru", "Russian did not activate");
    expect((await page.eval("document.title")) === "Настройки", "page title stayed English");
    expect((await page.eval("localStorage.getItem('macxenos-language')")) === "ru", "Russian was not saved");
    const titles = { home: "macXenos", graphics: "Графика", controller: "Контроллер", audio: "Звук и ЦП", profiles: "Профили", system: "Система" };
    for (const [id, expected] of Object.entries(titles)) {
      await page.open(base, `#${id}`);
      const title = await page.eval("document.querySelector('.blade[data-state=open] h2')?.textContent");
      expect(title === expected, `#${id}: ${title}`);
    }
    await page.eval(`import('/src/mock.ts').then(({ mockState }) => {
      const state = mockState();
      state.cvars.show_advanced_tab.value = true;
      window.__xeniaReceive(JSON.stringify(state));
    })`);
    await page.eval("window.location.hash = '#advanced'");
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval("document.querySelector('.blade[data-state=open] h2')?.textContent")) === "Дополнительно", "#advanced Russian title mismatch");
    const pane = "document.querySelector('.blade[data-state=open] .menu-detail:not([hidden])')";
    await page.open(base, "#graphics/upscaling");
    expect((await page.eval(`${pane}.textContent`)).includes("Билинейная"), "static renderer options stayed English");
    await page.open(base, "#controller/keyboard");
    expect((await page.eval(`${pane}.textContent`)).includes("Игрок 1"), "keyboard player options stayed English");
    await page.open(base, "#system/clock");
    expect((await page.eval(`${pane}.textContent`)).includes("Отключить переход на летнее время"), "native console labels stayed English");
    expect((await page.eval("import('/src/native.ts').then(({ getNative }) => getNative().console.fields.find((f) => f.id === 'language')?.value)")) === consoleLanguage, "dashboard language changed the console language");
    await page.eval(`import('/src/mock.ts').then(({ mockState }) => {
      const state = mockState();
      state.console.fields.find((f) => f.id === 'language').options.push({ value: 12, label: 'Russian' });
      state.console.fields.find((f) => f.id === 'country').options = [{ value: 88, label: 'RU' }, { value: 103, label: 'US' }];
      window.__xeniaReceive(JSON.stringify(state));
    })`);
    await page.eval("[...document.querySelectorAll('.blade[data-state=open] .menu-row')].find((b) => b.textContent.startsWith('Язык и регион')).click()");
    const consoleText = await page.eval(`${pane}.textContent`);
    expect(consoleText.includes("русский") && consoleText.includes("Россия"), `console choices were not localized: ${consoleText}`);
    await page.open(base, "#system/language");
    await page.eval("[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) [role=radio]')].find((b) => b.textContent === 'Как на моём Mac').click()");
    await page.eval("import('/src/i18n/index.ts').then((i18n) => i18n.setSystemLanguages(['ru-RU', 'en-US']))");
    expect((await page.eval("document.documentElement.lang")) === "ru", "Russian Mac language was not matched");
    await page.eval("[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) [role=radio]')].find((b) => b.textContent === 'English').click()");
    await page.open(base, "#graphics/upscaling");
    expect((await page.eval(`${pane}.textContent`)).includes("Bilinear"), "static renderer options stayed Russian");
    expect((await page.eval("document.title")) === "Preferences", "page title stayed Russian");
  },

  async "every language switches the blades, in its own name, and follows the Mac"(page, base) {
    const { readdirSync } = await import("node:fs");
    const codes = readdirSync(new URL("../src/i18n/catalogs/", import.meta.url))
      .filter((file) => file.endsWith(".ts"))
      .map((file) => file.slice(0, -3));
    const names = {
      da: "Dansk", de: "Deutsch", es: "Español", fi: "Suomi", fr: "Français", it: "Italiano", ja: "日本語", ko: "한국어",
      nb: "Norsk bokmål", nl: "Nederlands", pl: "Polski", "pt-BR": "Português (Brasil)", ru: "Русский", sv: "Svenska",
      "zh-Hans": "简体中文", "zh-Hant": "繁體中文"
    };
    for (const code of codes) {
      await page.open(base, "#system/language");
      const option = `[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) [role=radio]')].find((b) => b.textContent === ${JSON.stringify(names[code])})`;
      expect(await page.eval(`!!${option}`), `no option named ${names[code]} for ${code}`);
      expect((await page.eval(`${option}.querySelector('[lang]')?.lang`)) === code, `${code}'s name is not marked lang=${code}`);
      await page.eval(`${option}.click()`);
      expect((await page.eval("document.documentElement.lang")) === code, `${code} did not activate`);
      const want = await page.eval(`import('/src/i18n/catalogs/${code}.ts').then((m) => m.default["graphics.title"])`);
      await page.open(base, "#graphics");
      const title = await page.eval("document.querySelector('.blade[data-state=open] h2')?.textContent");
      expect(title === want, `${code}: Graphics reads ${title}, not ${want}`);
      await page.eval("localStorage.clear()");
    }
    // Same as my Mac: regional variants find their language; Portugal's
    // Portuguese reads Brazil's, Nynorsk Bokmål, Singapore's Chinese
    // Simplified.
    await page.open(base, "#system/language");
    for (const [tags, want] of [[["hu-HU", "fr-CA"], "fr"], [["es-MX"], "es"], [["zh-HK"], "zh-Hant"], [["pt-PT"], "pt-BR"], [["nn-NO"], "nb"], [["zh-SG"], "zh-Hans"], [["hu-HU"], "en"]]) {
      await page.eval(`import('/src/i18n/index.ts').then((i18n) => i18n.setSystemLanguages(${JSON.stringify(tags)}))`);
      const lang = await page.eval("document.documentElement.lang");
      expect(lang === want, `Mac languages ${tags} gave ${lang}, not ${want}`);
    }
  },

  async "Dashboard language offers Same as my Mac and English"(page, base) {
    await page.open(base, "#system/language");
    const row = await page.eval(
      "[...document.querySelectorAll('.blade[data-state=open] .menu-row')].map((e) => e.textContent).find((x) => x.startsWith('Dashboard language'))"
    );
    expect(row === "Dashboard languageEnglish", `row reads ${row}`);
    const options = await page.eval(
      "[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) [role=radio]')].map((b) => b.textContent)"
    );
    expect(options[0] === "Same as my Mac" && options.includes("English"), `options ${options}`);
    expect((await page.eval("document.documentElement.lang")) === "en", "lang is not en");
  },

  async "Animation holds speed and background; reduced motion holds the light still"(page, base) {
    await page.open(base, "#system/motion");
    const groups = await page.eval(
      "[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) .pref-group')].map((e) => e.textContent)"
    );
    expect(groups.join() === "Speed,Background", `groups ${groups}`);
    // The harness runs with the OS asking for reduced motion.
    expect((await page.eval("document.documentElement.dataset.background")) === "still", "light drifts under reduced motion");
    expect(
      (await page.eval("document.querySelector('.blade[data-state=open] .menu-detail:not([hidden]) .menu-note')?.textContent")) ===
        "Held still while motion is reduced.",
      "no note that the light is held"
    );
    // Let the chosen speed win over the OS: the light drifts.
    await page.eval("localStorage.setItem('macxenos-motion-override', 'on')");
    await page.open(base, "#system/motion");
    expect((await page.eval("document.documentElement.dataset.background")) === "shifting", "light does not drift");
    const animation = await page.eval(
      "getComputedStyle(document.querySelector('.blade[data-state=open] .blade-skin--panel'), '::before').animationName"
    );
    expect(animation === "blade-light-drift", `panel light animation is ${animation}`);
    // Still holds it.
    await page.eval("localStorage.setItem('macxenos-background', 'still')");
    await page.open(base, "#system/motion");
    expect((await page.eval("document.documentElement.dataset.background")) === "still", "Still does not hold the light");
  },

  async "Profiles shows each profile's gamercard"(page, base) {
    await page.open(base, "#profiles");
    const card = () =>
      page.eval(`(() => {
        const card = document.querySelector('.blade[data-state=open] .gamercard');
        return card && [card.querySelector('.gamercard-head').textContent,
          ...[...card.querySelectorAll('dd')].map((d) => d.textContent),
          card.querySelector('.gamercard-note') ? 'note' : ''].join('|');
      })()`);
    expect((await card()) === "dmug|10|1250|56|", `player one's card: ${await card()}`);
    await page.key("ArrowDown");
    expect((await card()) === "Player Two|–|–|–|note", `signed-out card: ${await card()}`);
  },

  async "Change gamer picture offers the official library and shows progress"(page, base) {
    await page.open(base, "#profiles");
    const rows = await page.eval("[...document.querySelectorAll('.blade[data-state=open] .menu-row')].map((e) => e.textContent).join('|')");
    expect(!rows.includes("Gamer pictures"), `Profiles still has a Gamer pictures row: ${rows}`);
    await page.key("Enter");
    await page.key("Enter");
    await page.eval("new Promise((r) => setTimeout(r, 300))");
    const note = "document.querySelector('.subblade .menu-note')?.textContent ?? ''";
    const text = await page.eval(note);
    expect(text.includes("official gamer picture library") && text.includes("archive.org") && text.includes("117 MB"), `note: ${text}`);
    await page.key("ArrowDown");
    expect((await page.eval("document.querySelector('.subblade-row[data-focused=true] .subblade-name')?.textContent")) === "More pictures", "no More pictures row");
    await page.key("Enter");
    expect(await page.eval("!!document.querySelector('.subblade [role=progressbar]')"), "no progress bar while downloading");
    expect((await page.eval("document.querySelector('.subblade-row[data-focused=true] .subblade-sub')?.textContent")) === "Downloading: 35%", "row does not show progress");
  },

  async "Cosmic glow follows the active pairing even after the achievement unlocks"(page, base) {
    await page.open(base, "#profiles");
    const set = (gamertag, picture) => page.eval(`(async () => {
      const { getNative } = await import("/src/native.ts");
      const state = structuredClone(getNative());
      Object.assign(state.profiles[0], ${JSON.stringify({gamertag, picture})});
      window.__xeniaReceive(JSON.stringify(state));
      await new Promise(r => setTimeout(r, 100));
    })()`);
    const icon = "/gamer-pictures/cosmic.png";
    const glowing = "document.querySelector('.gamercard-picture[data-cosmic]')";
    await set("Player", icon);
    expect(await page.eval("!" + glowing), "avatar alone");
    await set("Cosmic", icon);
    expect(await page.eval("!!" + glowing), "matching profile glows");
    await page.call("Emulation.setEmulatedMedia", { features: [{name: "prefers-reduced-motion", value: "reduce"}] });
    try {
      expect(await page.eval(`(() => {
        const style = getComputedStyle(${glowing});
        return style.animationName === "none" && style.boxShadow.includes("173, 255, 175");
      })()`), "steady halo under reduced motion");
    } finally { await page.call("Emulation.setEmulatedMedia", { features: [] }); }
    await set("Cosmic", "/gamer-pictures/robot.png");
    expect(await page.eval("!" + glowing), "changing picture ends glow");
    await set("Cosmic", icon);
    expect(await page.eval("!!" + glowing), "restoring the picture brings back the halo");
    await set("Player", icon);
    expect(await page.eval("!" + glowing), "renaming ends glow");
  },

  async "Cosmic Easter egg stays hidden until one profile matches both requirements"(page, base) {
    const toast = "document.querySelector('.toast-detail')?.textContent === 'The Real Cosmic'";
    const badge = "document.querySelector('.subblade')?.innerText.includes('The Real Cosmic')";
    const push = (profiles, notify = true) => page.eval(`(async () => {
      const { getNative } = await import("/src/native.ts");
      const state = structuredClone(getNative());
      state.profiles = ${JSON.stringify(profiles)};
      state.cvars.show_achievement_notification.value = ${notify};
      state.achievementTitles = [];
      window.__xeniaReceive(JSON.stringify(state));
      await new Promise(r => setTimeout(r, 180));
    })()`);
    await page.open(base, "#achievements");
    const first = { xuid: "E030000000000001", gamertag: "Cosmic", slot: 0, picture: "/content/tile_64.png?v=1" };
    const second = { xuid: "E030000000000002", gamertag: "Player", slot: 1, picture: "/gamer-pictures/cosmic.png" };
    await page.eval(`(() => {
      const original = window.fetch;
      window.fetch = (url, opts) => original(url === "/content/tile_64.png?v=1" ? "/gamer-pictures/robot.png" :
        url === "/content/tile_64.png?v=2" ? "/gamer-pictures/cosmic.png" : url, opts);
    })()`);
    await push([first, second]);
    expect(!(await page.eval(toast)) && !(await page.eval(badge)), "different players cannot combine requirements");
    first.picture = "/content/tile_64.png?v=2";
    await push([first, second]);
    expect(await page.eval(toast) && await page.eval(badge), "copied Cosmic tile earns the hidden badge");
    await page.open(base, "#achievements");
    await push([{ ...first, gamertag: "Changed", picture: "" }]);
    expect(await page.eval(badge) && !(await page.eval(toast)), "award survives restart and profile edits");
    await push([{ ...first, picture: second.picture }]);
    expect(!(await page.eval(toast)), "qualifying again does not repeat the toast");
    await push([second]);
    expect(!(await page.eval(badge)), "award belongs to the first profile only");
    await push([{ ...second, gamertag: "cosmic" }], false);
    expect(await page.eval(badge) && !(await page.eval(toast)), "renaming after picking the picture honors muted notifications");
  },

  async "only the first profile gets Cosmic by default"(page, base) {
    await page.open(base, "#profiles");
    expect(await page.eval(`(async () => {
      const { mockState, mockApply } = await import("/src/mock.ts");
      const create = (state, gamertag) => mockApply(state, { op: "profileCreate", gamertag });
      const first = create({ ...mockState(), profiles: [] }, "First");
      if (first.profiles[0].picture !== "/gamer-pictures/cosmic.png") return false;
      const existing = { ...first.profiles[0], slot: -1, picture: "/gamer-pictures/robot.png" };
      const second = create({ ...first, profiles: [existing] }, "Second");
      return second.profiles[0].picture === existing.picture && second.profiles[1].picture === "";
    })()`), "first account only, even with Player 1 signed out");
  },

  async "the picture picker sets a profile's gamer picture"(page, base) {
    await page.open(base, "#profiles");
    await page.key("Enter");
    expect((await page.eval("document.activeElement?.textContent")) === "Change gamer picture", "no Change button");
    await page.key("Enter");
    await page.eval("new Promise((r) => setTimeout(r, 300))");
    expect((await page.eval("document.querySelector('.subblade h2')?.textContent")) === "Gamer Picture", "picker not open");
    await page.key("Enter");
    expect((await page.eval("document.querySelectorAll('.subblade-tile').length")) === 176, "macXenos grid is not 176 pictures");
    const index = "[...document.querySelectorAll('.subblade-tile')].findIndex((t) => t.dataset.focused === 'true')";
    const start = await page.eval(index);
    expect(
      (await page.eval("document.querySelector('.subblade-tile[data-focused=true] img')?.getAttribute('src')")) ===
        "/gamer-pictures/robot.png",
      "the grid did not open on the profile's picture"
    );
    const across = await page.eval(
      "(() => { const t = [...document.querySelectorAll('.subblade-tile')]; return t.filter((x) => x.offsetTop === t[0].offsetTop).length; })()"
    );
    await page.key("ArrowRight");
    await page.key("ArrowDown");
    expect((await page.eval(index)) === start + 1 + across, `→ ↓ moved from ${start} to ${await page.eval(index)} (${across} across)`);
    await page.key("b");
    expect((await page.eval("document.querySelector('.subblade h2')?.textContent")) === "Gamer Picture", "B did not go back a level");
    await page.key("Enter");
    await page.key("Home");
    await page.key("ArrowRight");
    await page.key("a");
    await page.eval("new Promise((r) => setTimeout(r, 700))");
    expect(!(await page.eval("!!document.querySelector('.subblade-layer')")), "choosing did not close the picker");
    const card = await page.eval("document.querySelector('.blade[data-state=open] .gamercard-picture')?.getAttribute('src')");
    expect(card === "/gamer-pictures/abstract.png", `gamercard shows ${card}`);
  },

  async "a controller opens a drop-down, moves through it and picks"(page, base) {
    // As the app forwards a pad: window.__xeniaPad(button, down).
    const pad = (b) =>
      page.eval(`new Promise((r) => { window.__xeniaPad("${b}", true);
        setTimeout(() => { window.__xeniaPad("${b}", false); setTimeout(r, 120); }, 120); })`);
    const value = "document.querySelector('.blade[data-state=open] .pref-dropdown span')?.textContent";
    await page.open(base, "#graphics/resolution");
    await pad("a");
    expect(await page.eval("document.activeElement?.classList.contains('pref-dropdown')"), "A did not reach the drop-down");
    await pad("a");
    expect(await page.eval("!!document.querySelector('[role=listbox]')"), "A did not open the list");
    await pad("down");
    await pad("a");
    expect(!(await page.eval("!!document.querySelector('[role=listbox]')")), "A did not close the list");
    expect((await page.eval(value)) === "2x — 1440p", `picked ${await page.eval(value)}`);
  },

  async "Manage pictures shows the folder and deletes the library on a second A"(page, base) {
    await page.open(base, "#profiles");
    await page.eval(`import("/src/mock.ts").then(({ mockState }) => {
      const state = mockState();
      Object.assign(state.gamerPictures, { status: "ready", pictures: 10964, titles: 313, bytes: 87_300_000 });
      window.__xeniaReceive(JSON.stringify(state));
    })`);
    await page.key("Enter");
    await page.key("Enter");
    await page.eval("new Promise((r) => setTimeout(r, 300))");
    const row = "document.querySelector('.subblade-row[data-focused=true] .subblade-name')?.textContent";
    await page.key("End");
    expect((await page.eval(row)) === "Manage pictures", `last row is ${await page.eval(row)}`);
    await page.key("Enter");
    expect((await page.eval("document.querySelector('.subblade h2')?.textContent")) === "Manage pictures", "Manage did not open");
    expect((await page.eval(row)) === "Show in Finder", "first choice is not Show in Finder");
    await page.key("ArrowDown");
    await page.key("a");
    expect((await page.eval("document.querySelector('.subblade-action[data-armed]')?.textContent")) === "Press A again", "first A did not arm");
    await page.key("a");
    await page.eval("new Promise((r) => setTimeout(r, 200))");
    expect((await page.eval("document.querySelector('.subblade h2')?.textContent")) === "Gamer Picture", "did not return to the collections");
    await page.key("End");
    expect((await page.eval(row)) === "More pictures", "library still installed after delete");
  },

  async "Volume steps with left and right on the controller"(page, base) {
    await page.open(base, "#audio/volume");
    await page.key("Enter");
    const slider = "document.activeElement?.getAttribute('aria-valuenow')";
    expect((await page.eval(slider)) === "100", `volume starts at ${await page.eval(slider)}`);
    await page.key("ArrowLeft");
    await page.key("ArrowLeft");
    expect((await page.eval(slider)) === "90", `two steps left reads ${await page.eval(slider)}`);
    await page.key("ArrowRight");
    expect((await page.eval(slider)) === "95", `a step right reads ${await page.eval(slider)}`);
    const row = await page.eval("document.querySelector('.blade[data-state=open] .menu-row[data-focused=true]')?.textContent");
    expect(row === "Volume95%", `row reads ${row}`);
  },

  async "Anti-dead zones offer presets for each stick and a custom value"(page, base) {
    await page.open(base, "#controller/anti-deadzones");
    const pane = "document.querySelector('.blade[data-state=open] .menu-detail:not([hidden])')";
    const text = await page.eval(`${pane}.textContent`);
    for (const label of ["Left stick", "Right stick", "Off", "15%", "24%", "27%", "Custom"])
      expect(text.includes(label), `the pane lacks "${label}"`);
    const push = (edit) => page.eval(`import("/src/mock.ts").then(({ mockState }) => {
      const state = mockState();
      (${edit})(state);
      window.__xeniaReceive(JSON.stringify(state));
    })`);
    const sliders = `${pane}.querySelectorAll('[role=slider], input[type=range]').length`;
    expect((await page.eval(sliders)) === 0, "a slider shows with both sticks on a preset");
    // A value off the presets is Custom, and brings that stick's slider.
    await push("(s) => { s.cvars.right_stick_anti_deadzone_percentage.value = 0.2; }");
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval(sliders)) === 1, "no slider for a custom value");
    expect((await page.eval(`${pane}.textContent`)).includes("20%"), "the custom value is not shown");
  },

  async "Vibration offers a test, and says when a controller cannot rumble"(page, base) {
    await page.open(base, "#controller/vibration");
    const pane = "document.querySelector('.blade[data-state=open] .menu-detail:not([hidden])')";
    const test = `[...${pane}.querySelectorAll('button')].find((b) => b.textContent === 'Test vibration')`;
    expect(await page.eval(`!!${test}`), "no Test vibration button");
    expect((await page.eval(`${test}.getAttribute('aria-disabled')`)) === null,
      "the test is disabled with a controller that rumbles");
    const push = (edit) => page.eval(`import("/src/mock.ts").then(({ mockState }) => {
      const state = mockState();
      (${edit})(state);
      window.__xeniaReceive(JSON.stringify(state));
    })`);
    // A controller that reports no motors: named in a note, and nothing to test.
    await push("(s) => { s.controllers[0].rumble = false; s.controllers[0].name = 'Plain Pad'; }");
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval(`${pane}.textContent`)).includes("Plain Pad does not report vibration motors"),
      "no note for a controller without motors");
    expect((await page.eval(`${test}.getAttribute('aria-disabled')`)) === "true",
      "the test is offered for a controller without motors");
    // Vibration off: the test is unavailable and says why.
    await push("(s) => { s.cvars.vibration.value = false; }");
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval(`${pane}.textContent`)).includes("Turn vibration on to test it."),
      "no hint with vibration off");
    expect((await page.eval(`${test}.getAttribute('aria-disabled')`)) === "true",
      "the test is offered with vibration off");
    // No controller at all.
    await push("(s) => { s.controllers[0].present = false; }");
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval(`${pane}.textContent`)).includes("Connect a controller to test its vibration."),
      "no hint without a controller");
  },

  async "Game installs chooses a folder and goes back to the default"(page, base) {
    await page.open(base, "#system/installs");
    const pane = "document.querySelector('.blade[data-state=open] .menu-detail:not([hidden])')";
    const button = (label) =>
      `[...${pane}.querySelectorAll('button')].find((b) => b.textContent === '${label}')`;
    expect((await page.eval(`${pane}.textContent`)).includes("Default (the storage folder)"), "no default shown");
    await page.eval(`${button("Choose folder…")}.click()`);
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval(`${pane}.textContent`)).includes("/Volumes/Games/Chosen"), "chosen folder not shown");
    await page.eval(`${button("Use the default")}.click()`);
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval(`${pane}.textContent`)).includes("Default (the storage folder)"), "default not restored");
  },

  async "Game saves chooses a folder"(page, base) {
    await page.open(base, "#system/saves");
    const pane = "document.querySelector('.blade[data-state=open] .menu-detail:not([hidden])')";
    expect((await page.eval(`${pane}.textContent`)).includes("Default (Documents › macXenos › Saves)"), "no default shown");
    await page.eval(`[...${pane}.querySelectorAll('button')].find((b) => b.textContent === 'Choose folder…').click()`);
    await page.eval("new Promise((r) => setTimeout(r, 100))");
    expect((await page.eval(`${pane}.textContent`)).includes("/Volumes/Games/Chosen"), "chosen folder not shown");
    const row = await page.eval("document.querySelector('.blade[data-state=open] .menu-row[data-focused=true]')?.textContent");
    expect(row === "Game savesCustom", `row reads ${row}`);
  },

  async "Dashboard sounds puts the download first when missing"(page, base) {
    await page.open(base, "#system/sound");
    const order = await page.eval(`[...document.querySelectorAll('.blade[data-state=open] .menu-detail:not([hidden]) button')].map((b) => b.textContent)`);
    expect(order[0] === "Download sounds", `first control is ${order[0]}`);
  }
};

// A theme's own tests are beside it.
for (const dir of themes()) {
  const file = join(dir, "smoke.mjs");
  if (existsSync(file)) Object.assign(tests, (await import(pathToFileURL(file).href)).default({ expect, addTheme }));
}

const only = process.argv[2];
// SMOKE_SHARD=2/4 runs every fourth test, starting with the second: four
// processes side by side cover the suite in about a quarter of the time.
const [shard, shards] = (process.env.SMOKE_SHARD ?? "1/1").split("/").map(Number);
let failed = 0;
await withBlades(async (page, base) => {
  // Install before navigation because the theme pane refreshes as it opens.
  await page.call("Page.addScriptToEvaluateOnNewDocument", { source: `(() => {
    if (!location.origin.startsWith("http")) return;
    window.themeRequests = [];
    // The 1.4 Comet Cat's pictures and sounds, as anyone could have packed them.
    window.passivePack = async () => {
      const pack = JSON.parse((await import("/themes/comet-cat.macxenostheme?raw")).default);
      const plain = layers => layers.filter(l => l.image).map(({ gorge, oak, clouds, ...layer }) => layer);
      const { character, ...rest } = pack;
      return { ...rest, layers: plain(pack.layers), day: plain(pack.layers).sort((a, b) => a.image.length - b.image.length).slice(0, 1) };
    };
    if (localStorage.getItem("test-supporter")) document.addEventListener("readystatechange", () => {
      if (document.querySelector('meta[name="mx-r"]')) return;
      const mask = [0x6d,0x3a,0x91,0xc4,0x52,0xe7,0x18,0xa3,0x4f,0xd6,0x2b,0x89,0x71,0xf0,0x3c,0xbe];
      const raw = new TextEncoder().encode("mx1:test-supporter-key");
      const enc = Array.from(raw, (b, i) => String.fromCharCode(b ^ mask[i & 15] ^ ((i * 29 + 7) & 0xff))).join("");
      const m = document.createElement("meta");
      m.name = "mx-r";
      m.content = btoa(enc);
      document.head.appendChild(m);
    });
    const original = window.fetch;
    window.fetch = async (url, opts) => {
      const prefix = "https://macxenos.com/themes/";
      if (typeof url !== "string" || !url.startsWith(prefix)) return original(url,opts);
      const file = url.slice(prefix.length);
      themeRequests.push(file);
      if (localStorage.getItem("test-no-network")) throw Error("offline");
      if (file === "index.json") {
        const index = (await import("/themes/index.json")).default;
        const extra = {...index.themes[0],name:"Extra",file:"extra.macxenostheme",experimental:true};
        return Response.json({version:1,themes:[index.themes[0],extra]});
      }
      if (/^comet-cat-[0-9-]+\.macxenostheme$/.test(file)) return original("/theme-packs/comet-cat.macxenostheme");
      if (file === "comet-cat-night.jpg") return original("/themes/"+file);
      throw Error("unexpected package");
    };
  })()` });
  for (const [index, [name, test]] of Object.entries(tests).entries()) {
    if (index % shards !== shard - 1) continue;
    if (only && !name.includes(only)) continue;
    // The public source tree has the theme's sources, but not the site's files.
    if (/Comet Cat|theme that fails/.test(name) && !existsSync(new URL("../themes/index.json", import.meta.url))) {
      console.log("skip  " + name + " (the site's theme catalog is not here)");
      continue;
    }
    await page.eval("localStorage.clear()").catch(() => {});
    try {
      await test(page, base);
      console.log(`ok    ${name}`);
    } catch (error) {
      failed++;
      console.log(`FAIL  ${name}\n      ${error.message}`);
    }
  }
});
process.exit(failed ? 1 : 0);
