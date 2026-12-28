import { useThemeUpdates } from "../ui/theme-updates";
import { ThemeBrowser } from "../ui/theme-browser";
import type { BladeDef } from "../ui/blade";
import { Bullets } from "../ui/blade-menu";
import { send, setCvar, useNative, type NativeState } from "../native";
import {
  PreferenceOptions,
  PreferenceValue,
  ReducedMotionOverride,
  SoundValue
} from "../ui/preference-controls";
import { Aside, PaneAction } from "./parts";
import { moduleFor } from "../ui/theme-pack";
import { downloadDashSounds, packCredit } from "../ui/sound-offer";
import { Options, Value } from "../ui/settings-controls";
import { updateSchedule } from "../ui/update-offer";
import { openAcknowledgements } from "../ui/acknowledgements";
import { dashboardShortcuts } from "./home";
import { AVAILABLE, LOCALES, PSEUDO, t, themeText, useLanguage } from "../i18n";
import { getPreferences, usePreferences } from "../ui/preferences";

/** The official website, on About macXenos. */
const WEBSITE = "https://macxenos.com";
const REPOSITORY = "https://github.com/bourbonicfisky/macXenos";

/** Where the sounds come from, and the way to get them if they aren't here. */
function SoundSource() {
  const { dashSounds } = useNative();
  const credit = packCredit(dashSounds);
  switch (dashSounds.status) {
    case "ready":
      return <Aside>{t("dashboard.sound.downloaded", { credit })}</Aside>;
    case "downloading":
      return <Aside>{t("dashboard.sound.downloadingFrom", { credit })}</Aside>;
    case "missing":
    case "failed":
      return (
        <>
          <p className="m-0">{t("dashboard.sound.missing", { credit })}</p>
          {dashSounds.status === "failed" ? (
            <Aside>
              {dashSounds.error
                ? t("dashboard.sound.failedBecause", { error: dashSounds.error })
                : t("dashboard.sound.failed")}
            </Aside>
          ) : null}
          <PaneAction onSelect={downloadDashSounds}>
            {dashSounds.status === "failed" ? t("dashboard.sound.retry") : t("dashboard.sound.download")}
          </PaneAction>
        </>
      );
    default:
      return null;
  }
}

/** The Sound pane. Until the sounds are downloaded, getting them comes first;
    after that, the switch and volume, with the pack credited underneath. */
function SoundDetail() {
  const { dashSounds } = useNative();
  const mac = moduleFor(usePreferences().theme).macSounds;
  const needed = !mac && ( dashSounds.status === "missing" || dashSounds.status === "failed");
  const settings = (
    <>
      {needed ? <p className="pref-group m-0">{t("dashboard.sound.onceDownloaded")}</p> : null}
      <PreferenceOptions pref="sound" />
      <p className="pref-group">{t("pref.volume")}</p>
      <PreferenceOptions pref="volume" />
    </>
  );
  if (needed) {
    return (
      <>
        <SoundSource />
        {settings}
      </>
    );
  }
  return (
    <>
      <p>{mac ? mac() : t("dashboard.sound.detail")}</p>
      {settings}
      {mac ? null : <SoundSource />}
    </>
  );
}

/** The Animation pane's Background group: the choice, and why it isn't
    moving when motion is reduced. */
function BackgroundDetail() {
  usePreferences();
  const held = document.documentElement.dataset.background === "still" && getPreferences().background === "shifting";
  return (
    <>
      <p className="pref-group m-0">{t("pref.background")}</p>
      <p className="m-0">{t("dashboard.background.detail")}</p>
      <PreferenceOptions pref="background" />
      {held ? <Aside>{t("dashboard.background.reduced")}</Aside> : null}
    </>
  );
}

function ThemeValue() {
  const count = useThemeUpdates().length;
  return count ? <span className="theme-update-count">↑ {t("themes.update")} ({count})</span>
    : <PreferenceValue pref="theme" />;
}

/** The language the dashboard is in now, in its own words. */
function LanguageValue() {
  const language = useLanguage();
  if (language === PSEUDO) return <>Pseudo</>;
  return <span lang={language}>{LOCALES.find((locale) => locale.code === language)?.name}</span>;
}

/** The Sound row's value: what's playing, or why nothing is. */
function SoundRowValue() {
  const { dashSounds } = useNative();
  // The Mac's own sounds are always there.
  if (moduleFor(usePreferences().theme).macSounds) return <SoundValue />;
  if (dashSounds.status === "missing" || dashSounds.status === "failed") {
    return <>{t("dashboard.sound.notDownloaded")}</>;
  }
  if (dashSounds.status === "downloading") return <>{t("dashboard.sound.downloading")}</>;
  return <SoundValue />;
}

/** The blades' own look and sound, as on the site's Preferences blade. They
    lead the System blade (system.tsx) under a "Dashboard" heading. */
export function dashboard(state: NativeState): BladeDef {
  return {
    id: "dashboard",
    label: t("dashboard.tab"),
    title: t("dashboard.section"),
    tone: "teal",
    menu: [
      {
        id: "theme",
        label: t("pref.theme"),
        glyph: "theme",
        value: <ThemeValue />,
        heading: t("dashboard.theme.heading"),
        detail: (
          <>
            <p>{themeText("dashboard.theme.detail")}</p>
            <ThemeBrowser />
          </>
        )
      },
      ...moduleFor(getPreferences().theme).rows?.() ?? [],
      {
        // Speed, and whether the blades' light drifts: one row, two groups.
        id: "motion",
        label: t("dashboard.animation"),
        glyph: "motion",
        value: <PreferenceValue pref="motion" />,
        heading: t("dashboard.animation"),
        detail: (
          <>
            <p className="pref-group m-0">{t("dashboard.animation.speed")}</p>
            <p className="m-0">{t("dashboard.motion.detail")}</p>
            <PreferenceOptions pref="motion" />
            <ReducedMotionOverride />
            <BackgroundDetail />
          </>
        )
      },
      {
        id: "sound",
        label: t("dashboard.sound"),
        glyph: "sound",
        value: <SoundRowValue />,
        heading: t("dashboard.sound"),
        detail: <SoundDetail />
      },
      {
        id: "freeze",
        label: t("dashboard.pause"),
        glyph: "play",
        value: <Value name="dashboard_freezes_game" />,
        heading: t("dashboard.pause"),
        detail: (
          <>
            <p>{t("dashboard.pause.detail")}</p>
            <Options
              name="dashboard_freezes_game"
              title={t("dashboard.pause")}
              options={[
                { value: true, label: t("common.on"), recommended: true },
                { value: false, label: t("common.off") }
              ]}
            />
          </>
        )
      },
      {
        id: "notifications",
        label: t("dashboard.notifications"),
        glyph: "bell",
        value: <PreferenceValue pref="notifications" />,
        heading: t("pref.notifications"),
        detail: (
          <>
            <p>{t("dashboard.notifications.detail")}</p>
            <PreferenceOptions pref="notifications" />
            <p className="pref-group">{t("dashboard.notifications.background")}</p>
            <Options
              name="notification_background"
              title={t("dashboard.notifications.background")}
              options={[
                { value: "solid", label: t("dashboard.notifications.background.solid"), recommended: true },
                { value: "translucent", label: t("dashboard.notifications.background.translucent") },
                { value: "transparent", label: t("dashboard.notifications.background.transparent") }
              ]}
            />
            <p className="pref-group">{t("dashboard.notifications.size")}</p>
            <Options
              name="notification_size"
              title={t("dashboard.notifications.size")}
              options={[
                { value: "small", label: t("dashboard.notifications.size.small") },
                { value: "medium", label: t("dashboard.notifications.size.medium"), recommended: true },
                { value: "large", label: t("dashboard.notifications.size.large") }
              ]}
            />
          </>
        )
      },
      {
        id: "smart-scroll",
        label: t("pref.smartScroll"),
        glyph: "speed",
        value: <PreferenceValue pref="smartScroll" />,
        heading: t("pref.smartScroll"),
        detail: (
          <>
            <p>{t("dashboard.smartScroll.detail")}</p>
            <PreferenceOptions pref="smartScroll" />
          </>
        )
      },
      {
        id: "color-vision",
        label: t("pref.colorVision"),
        glyph: "theme",
        value: <PreferenceValue pref="colorVision" />,
        heading: t("dashboard.colorVision.heading"),
        detail: (
          <>
            <p>{t("dashboard.colorVision.detail")}</p>
            <PreferenceOptions pref="colorVision" />
            <ul className="color-vision-preview" aria-label={t("dashboard.colorVision.preview")}>
              <li className="color-vision-preview-selected"><span aria-hidden="true">✓</span>{t("dashboard.colorVision.selected")}</li>
              <li className="pane-warning"><span className="pane-warning-mark" aria-hidden="true">!</span>{t("dashboard.colorVision.warning")}</li>
              <li><span aria-hidden="true">—</span>{t("dashboard.colorVision.unavailable")}</li>
            </ul>
            <Aside>{t("dashboard.colorVision.scope")}</Aside>
          </>
        )
      },
      {
        id: "language",
        label: t("pref.language"),
        glyph: "globe",
        value: <LanguageValue />,
        heading: t("pref.language"),
        detail: (
          <>
            <p>{t("dashboard.language.detail")}</p>
            <PreferenceOptions pref="language" />
            {AVAILABLE.length < 2 ? <Aside>{t("dashboard.language.more")}</Aside> : null}
          </>
        )
      },
      {
        id: "shortcuts",
        label: t("dashboard.shortcuts"),
        glyph: "keys",
        heading: t("dashboard.shortcuts.heading"),
        detail: (
          <>
            <Bullets
              items={[
                t("dashboard.shortcuts.blades"),
                t("dashboard.shortcuts.rows"),
                t("dashboard.shortcuts.open"),
                t("dashboard.shortcuts.options"),
                t("dashboard.shortcuts.back"),
                t("dashboard.shortcuts.hide"),
                themeText("dashboard.shortcuts.theme"),
                t("dashboard.shortcuts.show", { ways: dashboardShortcuts(state) })
              ]}
            />
            <Aside>{t("dashboard.shortcuts.saved")}</Aside>
          </>
        )
      },
      {
        id: "software-update",
        label: t("dashboard.update"),
        glyph: "clock",
        value: state.updater.available ? (
          <Value name="check_for_updates" options={updateSchedule()} />
        ) : (
          <>{t("dashboard.update.unavailableShort")}</>
        ),
        heading: t("dashboard.update"),
        detail: state.updater.available ? (
          <>
            <p>{t("dashboard.update.detail")}</p>
            <PaneAction onSelect={() => send({ op: "action", id: "checkForUpdates" })}>
              {t("dashboard.update.check")}
            </PaneAction>
            <p className="pref-group">{t("dashboard.update.when")}</p>
            <Options
              name="check_for_updates"
              title={t("dashboard.update.when")}
              options={updateSchedule()}
              dropdown
            />
          </>
        ) : (
          <p>{t("dashboard.update.unavailable")}</p>
        )
      },
      {
        id: "about",
        label: t("dashboard.about"),
        glyph: "question",
        value: <>{state.appVersion ? state.appVersion.replace(/^1\.0 /, "") : ""}</>,
        heading: t("dashboard.about.heading", { version: state.appVersion }),
        detail: (
          <>
            <p>{t("dashboard.about.detail")}</p>
            {/* Opens in the Mac's browser (blades_overlay_mac.mm). */}
            <p className="m-0">
              <a className="pane-link" href={WEBSITE}>
                macxenos.com
              </a>
            </p>
            <p className="m-0">
              <a className="pane-link" href={REPOSITORY}>
                {REPOSITORY.replace("https://", "")}
              </a>
            </p>
            <p className="menu-spec m-0 text-[0.85em]">
              {t("dashboard.about.build", { build: state.appBuild || t("dashboard.about.unknownBuild") })}
            </p>
            <PaneAction onSelect={openAcknowledgements}>{t("dashboard.about.acknowledgements")}</PaneAction>
          </>
        )
      }
    ]
  };
}
