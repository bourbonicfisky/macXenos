import { useAmbience, useMenuBackground, useStarDensity } from "./theme-options";
import { useRef, useState, type ReactNode } from "react";
import { t } from "../i18n";
import { useNative } from "../native";
import { PaneAction } from "../content/parts";
import {
  themeTitle, allowedPack, demo, experimentalEnabled, install, installed, keptPack, maxThemeBytes,
  moduleFor, openingId, packFor, removable, removePack
} from "./theme-pack";
import { setPreference, usePreferences } from "./preferences";
import { ThemePreviews, ThemeThumbnail, useGallery } from "./theme-previews";
import { PreferenceOptions } from "./preference-controls";
import { describe, download, freshen, updateTheme, reconcileOffers, useThemeUpdates, useVersion, type Entry } from "./theme-updates";

function summary(name: string, entry?: Entry) {
  switch (name) {
    case "Comet Cat": return t("themes.comet");
    case "Neon Rain": return t("themes.avenue");
    case "Metro": return t("themes.metro");
    case "Hotaru Castle": return t("themes.hotaru");
    case "Snow Leopard": return t("themes.leopard");
    case "Origins": return t("themes.origins");
    case "Monument": return t("themes.monument");
    default: return (entry && describe(entry)) || t("themes.custom");
  }
}

function ThemeRow({ name, fallback, title, description, version }: {
  name?: string; fallback?: string;
  title: ReactNode; description: string; version: string;
}) {
  return <span className="theme-row">
    <ThemeThumbnail name={name} fallback={fallback} />
    <b>{title}</b>
    <small>{description}</small>
    <span className="theme-release">{version}</span>
  </span>;
}

// Always expose the original dashboard, independently of the active pack's
// layout and the network. Day/Night is a separate preference on Blades.
function ThemePicker({ entries }: { entries: Entry[] }) {
  const { appVersion } = useNative();
  const { theme } = usePreferences();
  const selected = packFor(theme);
  // The last choice wins, however long an earlier one's download takes.
  const wanted = useRef("");
  const [fetching, setFetching] = useState("");
  function choose(name: string) {
    wanted.current = name;
    setFetching("");
    if (!name) { if (selected) setPreference("theme", "system"); return; }
    if (name === selected?.name) return;
    const change = () => {
      if (wanted.current !== name) return;
      setFetching("");
      setPreference("theme", openingId(`pack:${name}`));
    };
    // A newer release is put in first, without asking.
    const update = freshen(name);
    if (!update) return change();
    setFetching(name);
    void update.then(change);
  }
  return <div className="theme-picker theme-list" role="radiogroup" aria-orientation="vertical" aria-label={t("pref.theme")}>
    <button type="button" role="radio" aria-checked={!selected} className="pref-option rounded-row"
      onClick={() => choose("")}>
      <ThemeRow title={t("mobileMenu.blades")} description={t("themes.blades")}
        version={appVersion ? `v${appVersion}` : "—"} />
    </button>
    {installed().map(pack =>
      <button key={pack.name} type="button" role="radio" aria-checked={selected === pack}
        className="pref-option rounded-row"
        aria-busy={fetching === pack.name || undefined} onClick={() => choose(pack.name)}>
        <ThemeRow name={pack.name} fallback={pack.layers.find(layer => layer.image)?.image}
          title={themeTitle(pack)} version={`v${pack.release}`}
          description={fetching === pack.name ? t("themes.loading") : summary(pack.name, entries.find(e => e.name === pack.name))} />
      </button>)}
  </div>;
}

const patreon = "https://www.patreon.com/dmug";

/** Themes this edition can only look at: what each is, and where to get them. */
function PatronThemes({ entries }: { entries: Entry[] }) {
  return <section className="theme-patrons" aria-labelledby="theme-patrons">
    <h3 id="theme-patrons"><a className="pane-link" href={patreon}>{t("themes.patreonOnly")}</a></h3>
    {entries.map(entry => <div key={entry.name} className="theme-locked">
      <ThemeRow name={entry.name} version={`v${entry.release}`} description={summary(entry.name,entry)}
        title={<><svg viewBox="0 0 12 14" role="img" aria-label={t("themes.locked")}>
          <path d="M3 6V4a3 3 0 0 1 6 0v2h1.500v8h-9V6Zm1.700 0h2.600V4a1.300 1.300 0 0 0-2.600 0Z" />
        </svg>{themeTitle(entry)}</>} />
    </div>)}
  </section>;
}

export function ThemeBrowser() {
  const { theme } = usePreferences();
  const updates = useThemeUpdates();
  const panel = useMenuBackground(theme);
  const pack = packFor(theme);
  const { Options } = moduleFor(theme);
  const ambience = useAmbience(theme, pack);
  const density = useStarDensity(theme);
  const { entries, previews, online, refresh } = useGallery();
  const [busy, setBusy] = useState(false);
  const [status, setStatus] = useState("");
  async function run(action: () => Promise<void>) {
    setStatus("");
    setBusy(true);
    try { await action(); }
    catch (e) {
      if (e instanceof Error && e.message === "Duplicate") setStatus(t("themes.duplicate"));
      else if (e instanceof Error && e.message === "Edition") setStatus(t("themes.experimentalOnly"));
      else if (e instanceof Error && e.message.startsWith("AppVersion:")) {
        setStatus(t("themes.requiresApp", { version: e.message.slice(11) }));
      } else if (e instanceof DOMException && e.name === "QuotaExceededError") setStatus(t("themes.full"));
      else setStatus(t("themes.error"));
    } finally { setBusy(false); }
  }
  function chooseFile() {
    const input = document.createElement("input");
    input.type = "file";
    input.accept = ".macxenostheme";
    input.onchange = () => {
      const file = input.files?.[0];
      if (file) void run(async () => setPreference("theme", openingId(await install(file))));
    };
    input.click();
  }
  function offer(entry: Entry) {
    if (keptPack(entry.name)) return null;
    const incompatible = !entry.versions.length;
    return <PaneAction key={entry.name} disabled={busy || !online || incompatible}
      onSelect={() => run(async () => {
        const file = await download(entry.file, maxThemeBytes, Boolean(entry.experimental));
        setPreference("theme", openingId(await install(file, entry)));
      })}><ThemeRow name={entry.name} title={<>↓ {themeTitle(entry)}</>} version={`v${entry.release}`}
        description={incompatible ? t("themes.requiresApp", { version: entry.minAppVersion! }) : summary(entry.name,entry)} /></PaneAction>;
  }
  const locked = entries.filter(entry => !allowedPack(entry));
  const listed = pack && entries.find(entry => entry.name === pack.name && allowedPack(entry));
  return <ThemePreviews.Provider value={previews}>
    <ThemePicker entries={entries} />
    <div className="grid gap-1">
      {entries.filter(allowedPack).map(offer)}
      {locked.length > 0 && <PatronThemes entries={locked} />}
    </div>
    {!pack && <PreferenceOptions pref="theme" />}
    <div className="grid gap-1">
      {Options && <Options theme={theme} />}
      {updates.map(entry =>
        <div key={entry.name} className="grid gap-0.5">
          <PaneAction disabled={busy || !online}
            onSelect={() => run(() => updateTheme(entry))}>
            <ThemeRow name={entry.name} title={<>{t("themes.update")} · {themeTitle(entry)}</>} description={summary(entry.name,entry)}
              version={`v${keptPack(entry.name)?.release} → v${entry.release}`} />
          </PaneAction>
          {entry.notes && <small className="break-words opacity-80">{entry.notes}</small>}
        </div>)}
      {listed && listed.versions.length > 1 &&
        <div className="flex flex-wrap items-center gap-2 my-1" role="radiogroup" aria-label={t("themes.version")}>
          <span>{t("themes.version")}</span>
          {listed.versions.map(version =>
            <button key={version.release} type="button" className="pref-option rounded-row px-3 py-1" role="radio"
              aria-checked={version.release === pack.release} disabled={busy || !online}
              onClick={() => void run(() => useVersion(listed, version))}>{version.release}</button>)}
        </div>}
      {pack?.layout === "tiles" && !pack.chrome &&
        <button className="pref-option rounded-row justify-self-start px-3 py-1" type="button"
          role="switch" aria-checked={panel.enabled} onClick={panel.toggle}>
          {t("themes.panel")} · {t(panel.enabled ? "common.on" : "common.off")}
        </button>}
      {ambience.track &&
        <button type="button" role="switch" className="pref-option rounded-row justify-self-start px-3 py-1"
          aria-checked={ambience.enabled} onClick={ambience.toggle}>
          {t("themes.ambient")} · {ambience.track.label} · {t(ambience.enabled ? "common.on" : "common.off")}
        </button>}
      {ambience.track?.density &&
        <div className="flex flex-wrap items-center gap-2 my-1" role="radiogroup"
          aria-label={t("themes.density", { name: ambience.track.label })}>
          <span>{t("themes.density", { name: ambience.track.label })}</span>
          {(["low", "normal", "high"] as const).map((value, index) =>
            <button key={value} type="button" className="pref-option rounded-row px-3 py-1"
              role="radio" aria-checked={ambience.density.value === value} onClick={() => ambience.density.set(value)}>
              {["½×", "1×", "2×"][index]}
            </button>)}
        </div>}
      {ambience.track?.credit && <small className="break-words opacity-80">{ambience.track.credit}</small>}
      {[...pack?.layers ?? [], ...pack?.day ?? []].some(l => l.meteor) &&
        <div className="flex flex-wrap items-center gap-2 my-1" role="radiogroup" aria-label={t("themes.stars")}>
          <span>{t("themes.stars")}</span>
          {(["off","low","normal","high"] as const).map((value, index) =>
            <button key={value} type="button" className="pref-option rounded-row px-3 py-1"
              role="radio" aria-checked={density.value === value} onClick={() => density.set(value)}>
              {[t("common.off"), "½×", "1×", "2×"][index]}
            </button>)}
        </div>}
      {!entries.length && !online && !packFor("pack:" + demo) && <PaneAction disabled onSelect={() => {}}>↓ {demo}</PaneAction>}
      <PaneAction disabled={busy} onSelect={refresh}>{t("themes.browse")}</PaneAction>
      <PaneAction quiet disabled={busy} onSelect={chooseFile}>{t("themes.import")}</PaneAction>
      {removable(theme) && <PaneAction quiet disabled={busy} onSelect={() => run(async () => {
        await removePack(theme);
        reconcileOffers();
        setPreference("theme", "system");
      })}>{t("themes.remove")}</PaneAction>}
      {!locked.length && !experimentalEnabled && <a className="pane-link" href={patreon}>{t("themes.support")}</a>}
      <span role="status">{busy ? t("themes.loading") : status || (online && !entries.length ? t("themes.empty") : "")}</span>
    </div>
  </ThemePreviews.Provider>;
}
