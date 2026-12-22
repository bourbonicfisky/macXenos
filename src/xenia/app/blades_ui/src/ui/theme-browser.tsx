import { useAmbience, useMenuBackground, useStarDensity } from "./theme-options";
import { useState } from "react";
import { t } from "../i18n";
import { PaneAction } from "../content/parts";
import { installed, packId, allowed, demo, downloadsEnabled, install, maxBytes, newer, packFor, removable, removePack } from "./theme-pack";
import { setPreference, usePreferences } from "./preferences";
import { ThemePreviews, ThemeThumbnail, useGallery } from "./theme-previews";
import { PreferenceOptions } from "./preference-controls";
import { download, updateTheme, reconcileOffers, useThemeUpdates, type Entry } from "./theme-updates";

// Always expose the original dashboard, independently of the active pack's
// layout and the network. Day/Night is a separate preference on Blades.
function ThemePicker() {
  const { theme } = usePreferences();
  const selected = packFor(theme);
  return <div className="theme-picker" role="radiogroup" aria-label={t("pref.theme")}>
    <button type="button" role="radio" aria-checked={!selected} className="pref-option rounded-row"
      onClick={() => { if (selected) setPreference("theme", "system"); }}>
      <img className="theme-thumbnail" src="/blades-preview.jpg" alt="" />
      {t("mobileMenu.blades")}
    </button>
    {installed().map(pack =>
      <button key={pack.name} type="button" role="radio" aria-checked={selected === pack}
        className="pref-option rounded-row"
        onClick={() => { if (selected !== pack) setPreference("theme", packId(pack)); }}>
        <ThemeThumbnail name={pack.name} />{pack.name}
      </button>)}
  </div>;
}

export function ThemeBrowser() {
  const { theme } = usePreferences();
  const updates = useThemeUpdates();
  const panel = useMenuBackground(theme);
  const pack = packFor(theme);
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
      setStatus(e instanceof Error && e.message === "Duplicate" ? t("themes.duplicate") :
        e instanceof DOMException && e.name === "QuotaExceededError" ? t("themes.full") : t("themes.error"));
    } finally { setBusy(false); }
  }
  function isUpdate(entry: Entry) {
    const current = packFor("pack:" + entry.name);
    return current && newer(entry.release, current.release);
  }
  function chooseFile() {
    const input = document.createElement("input");
    input.type = "file";
    input.accept = ".macxenostheme";
    input.onchange = () => {
      const file = input.files?.[0];
      if (file) void run(async () => setPreference("theme", await install(file)));
    };
    input.click();
  }
  return <ThemePreviews.Provider value={previews}>
    <ThemePicker />
    {!pack && <PreferenceOptions pref="theme" />}
    <div className="grid gap-1">
      {pack && <span>{pack.name} · v{pack.release}</span>}
      {updates.filter(isUpdate).map(entry =>
        <PaneAction key={entry.name} disabled={busy || !online || !allowed(entry.name)}
          onSelect={() => run(() => updateTheme(entry))}>
          <ThemeThumbnail name={entry.name} />{t("themes.update")} · {entry.name} v{packFor("pack:" + entry.name)?.release} → v{entry.release}
        </PaneAction>)}
      {pack?.layout === "tiles" &&
        <button className="pref-option rounded-row justify-self-start px-3 py-1" type="button"
          role="switch" aria-checked={panel.enabled} onClick={panel.toggle}>
          {t("themes.panel")} · {t(panel.enabled ? "common.on" : "common.off")}
        </button>}
      {ambience.track &&
        <button type="button" role="switch" className="pref-option rounded-row justify-self-start px-3 py-1"
          aria-checked={ambience.enabled} onClick={ambience.toggle}>
          {t("themes.ambient")} · {ambience.track.label} · {t(ambience.enabled ? "common.on" : "common.off")}
        </button>}
      {ambience.track?.credit && <small className="break-words opacity-80">{ambience.track.credit}</small>}
      {(pack?.layers.some(l => l.meteor) || pack?.day?.some(l => l.meteor)) &&
        <div className="flex flex-wrap items-center gap-2 my-1" role="radiogroup" aria-label={t("themes.stars")}>
          <span>{t("themes.stars")}</span>
          {(["off","low","normal","high"] as const).map((value, index) =>
            <button key={value} type="button" className="pref-option rounded-row px-3 py-1"
              role="radio" aria-checked={density.value === value} onClick={() => density.set(value)}>
              {[t("common.off"), "½×", "1×", "2×"][index]}
            </button>)}
        </div>}
      {!entries.length && !online && !packFor("pack:" + demo) && <PaneAction disabled onSelect={() => {}}>↓ {demo}</PaneAction>}
      {entries.map(entry => !packFor("pack:" + entry.name) &&
        <PaneAction key={entry.name} disabled={busy || !online || !allowed(entry.name)} onSelect={() => run(async () => {
          const file = await download(entry.file, maxBytes);
          setPreference("theme", await install(file, entry));
        })}><ThemeThumbnail name={entry.name} />↓ {entry.name}</PaneAction>)}
      <PaneAction disabled={busy || (!downloadsEnabled && online)} onSelect={refresh}>{t("themes.browse")}</PaneAction>
      <PaneAction quiet disabled={busy || !downloadsEnabled} onSelect={chooseFile}>{t("themes.import")}</PaneAction>
      {removable(theme) && <PaneAction quiet disabled={busy} onSelect={() => run(async () => {
        await removePack(theme);
        reconcileOffers();
        setPreference("theme", "system");
      })}>{t("themes.remove")}</PaneAction>}
      {!downloadsEnabled && <a className="pane-link" href="https://www.patreon.com/dmug">{t("themes.support")}</a>}
      <span role="status">{busy ? t("themes.loading") : status || (online && !entries.length ? t("themes.empty") : "")}</span>
    </div>
  </ThemePreviews.Provider>;
}
