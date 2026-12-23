import type { BladeDef } from "../ui/blade";
import { send, useNative, type NativeState, type StoragePaths } from "../native";
import {
  ConsoleCheck,
  ConsoleLockNote,
  ConsoleOptions,
  ConsoleReadout,
  ConsoleSlider,
  ConsoleValue
} from "../ui/console-controls";
import { Check, NextLaunchNote, Options, Value, type Option } from "../ui/settings-controls";
import { Aside, PaneAction } from "./parts";
import { showToast } from "../ui/toast";
import { dashboard } from "./dashboard";
import { t } from "../i18n";

const LOG_LEVELS: Option[] = [
  { value: 0, get label() { return t("system.errors"); }, get short() { return t("system.errors"); } },
  { value: 1, get label() { return t("system.warnings"); }, get short() { return t("system.warnings"); } },
  { value: 2, get label() { return t("system.information"); }, get short() { return t("system.info"); } },
  { value: 3, get label() { return t("system.everything"); }, get short() { return t("system.debug"); } }
];

/** A folder setting: where it is now, the picker, Reveal in Finder, and back to default. */
function FolderSetting({ name, title, fallback, pickerTitle, heading, description }: {
  name: keyof StoragePaths;
  title: string;
  fallback: string;
  pickerTitle: string;
  heading?: string;
  description?: string;
}) {
  const { cvars, storagePaths } = useNative();
  const cvar = cvars[name];
  if (!cvar) return null;
  const chosen = String(cvar.value);
  const resolved = storagePaths?.[name] || "";
  return (
    <>
      <p className="pref-group">{heading ?? t("folder.folder")}</p>
      {description ? <p className="menu-note m-0 text-[0.8em]">{description}</p> : null}
      <p className="m-0 break-all">{chosen || resolved || fallback}</p>
      {!chosen && resolved ? (
        <p className="menu-note m-0 text-[0.78em]">{fallback}</p>
      ) : null}
      <div className="flex flex-wrap gap-[0.5em]">
        <PaneAction onSelect={() => send({ op: "pickFolder", name, title: pickerTitle })}>
          {t("folder.choose")}
        </PaneAction>
        <PaneAction onSelect={() => send({ op: "revealFolder", name })}>
          {t("folder.reveal")}
        </PaneAction>
        <PaneAction
          disabled={!chosen}
          onSelect={() => {
            send({ op: "reset", name });
            showToast(t("toast.preferenceSaved"), t("folder.toastDefault", { name: title }));
          }}
        >
          {t("folder.useDefault")}
        </PaneAction>
      </div>
    </>
  );
}

/** System Settings > Privacy & Security. macOS has no link to its Local
    Network pane (checked on macOS 27: Privacy_Microphone opens its pane,
    Privacy_LocalNetwork only Privacy & Security), so the text names it. The
    page's navigation policy (blades_overlay_mac.mm) hands this to macOS. */
const PRIVACY_SECURITY_SETTINGS = "x-apple.systempreferences:com.apple.preference.security";

const folderValue = (v: unknown) => (String(v) ? t("folder.custom") : t("folder.default"));

export function system(state: NativeState): BladeDef {
  // The dashboard's own settings first, then the console's.
  const dashboardRows = dashboard(state).menu.map((item, index) =>
    index === 0 ? { ...item, section: t("dashboard.section") } : item
  );
  return {
    id: "system",
    label: t("system.tab"),
    title: t("system.title"),
    tone: "purple",
    menu: [
      ...dashboardRows,
      {
        // "language" is the dashboard's own, on the same blade.
        id: "console-language",
        section: t("system.title"),
        label: t("system.languageAndRegion"),
        glyph: "globe",
        value: <ConsoleValue id="language" />,
        heading: t("system.languageAndRegion"),
        detail: (
          <>
            <p>{t("system.language.detail")}</p>
            <p className="pref-group">{t("system.language")}</p>
            <ConsoleOptions id="language" />
            <p className="pref-group">{t("system.country")}</p>
            <ConsoleOptions id="country" />
            <ConsoleLockNote />
          </>
        )
      },
      {
        id: "clock",
        label: t("system.dateAndTime"),
        glyph: "clock",
        value: <ConsoleValue id="time_zone" />,
        heading: t("system.dateAndTime"),
        detail: (
          <>
            <p>{t("system.clock.detail")}</p>
            <ConsoleOptions id="time_zone" />
            <ConsoleCheck id="dst_off" />
            <ConsoleCheck id="clock_24h" />
            <ConsoleLockNote />
          </>
        )
      },
      {
        id: "audio-output",
        label: t("audio.output"),
        glyph: "sound",
        heading: t("audio.output"),
        detail: (
          <>
            <p>{t("system.audio.detail")}</p>
            <ConsoleCheck id="audio_mono" />
            <ConsoleCheck id="dolby_pro_logic" />
            <ConsoleCheck id="dolby_digital" />
            <ConsoleCheck id="dolby_digital_wma_pro" />
            <p className="pref-group">{t("system.musicPlayerVolume")}</p>
            <ConsoleSlider id="music_volume" />
            <ConsoleLockNote />
          </>
        )
      },
      {
        id: "family",
        label: t("system.familySettings"),
        glyph: "shield",
        value: <ConsoleValue id="parental_control" />,
        heading: t("system.familySettings"),
        detail: (
          <>
            <p>{t("system.family.detail")}</p>
            <ConsoleCheck id="parental_control" />
            <ConsoleLockNote />
          </>
        )
      },
      {
        id: "console",
        label: t("system.console"),
        glyph: "console",
        heading: t("system.console"),
        detail: (
          <>
            <p>{t("system.console.detail")}</p>
            <ConsoleCheck id="dashboard_initialized" />
            <ConsoleCheck id="iptv_initialized" />
            <ConsoleCheck id="dvr_initialized" />
            <ConsoleCheck id="kinect_initialized" />
            <ConsoleReadout id="mac_address" />
            <ConsoleReadout id="network_id" />
            <PaneAction
              onSelect={() => {
                send({ op: "consoleReset" });
                showToast(t("console.settings"), t("settings.defaults"));
              }}
            >
              {t("system.resetConsoleSettings")}
            </PaneAction>
            <ConsoleLockNote />
          </>
        )
      },
      {
        id: "system-link",
        label: t("system.systemLink"),
        glyph: "plug",
        heading: t("system.systemLink"),
        detail: (
          <>
            <p>{t("system.systemLink.detail")}</p>
            <p>{t("system.systemLink.localNetwork")}</p>
            <PaneAction
              onSelect={() => {
                window.location.href = PRIVACY_SECURITY_SETTINGS;
              }}
            >
              {t("system.openPrivacySecurity")}
            </PaneAction>
          </>
        )
      },
      {
        id: "storage",
        label: t("advanced.storage"),
        glyph: "folder",
        heading: t("advanced.storage"),
        detail: (
          <>
            <p>{t("system.storage.detail")}</p>
            <FolderSetting
              name="content_root"
              heading={t("system.savesAndContent")}
              description={t("system.content.detail")}
              title={t("system.contentFolder")}
              fallback={t("system.content.default")}
              pickerTitle={t("system.content.pickerTitle")}
            />
            <FolderSetting
              name="cache_root"
              heading={t("system.caches")}
              description={t("system.cache.detail")}
              title={t("system.cacheFolder")}
              fallback={t("system.cache.default")}
              pickerTitle={t("system.cache.pickerTitle")}
            />
            <FolderSetting
              name="storage_root"
              heading={t("system.settingsAndProfiles")}
              description={t("system.storage.folderDetail")}
              title={t("system.storageFolder")}
              fallback={t("system.storage.default")}
              pickerTitle={t("system.storage.pickerTitle")}
            />
            <p className="pref-group">{t("system.consoleDrives")}</p>
            <Check name="mount_cache" label={t("system.mountCache")} />
            <Check name="mount_scratch" label={t("system.mountScratch")} />
            <Check name="mount_memory_unit" label={t("system.mountMemoryUnit")} />
            <NextLaunchNote names={["content_root", "cache_root", "storage_root", "mount_cache", "mount_scratch", "mount_memory_unit"]} />
          </>
        )
      },
      {
        id: "saves",
        label: t("saves.label"),
        glyph: "people",
        value: <Value name="save_root" format={folderValue} />,
        heading: t("saves.label"),
        detail: (
          <>
            <p>{t("saves.detail")}</p>
            <FolderSetting
              name="save_root"
              title={t("saves.label")}
              fallback={String(state.cvars.content_root?.value || "") ? t("saves.defaultContent") : t("saves.default")}
              pickerTitle={t("saves.pickerTitle")}
            />
            <Aside>{t("saves.note")}</Aside>
            <NextLaunchNote names={["save_root"]} whenChanged />
          </>
        )
      },
      {
        id: "installs",
        label: t("installs.label"),
        glyph: "disc",
        value: <Value name="install_root" format={folderValue} />,
        heading: t("installs.label"),
        detail: (
          <>
            <p>{t("installs.detail")}</p>
            <FolderSetting
              name="install_root"
              title={t("installs.label")}
              fallback={t("installs.default")}
              pickerTitle={t("installs.pickerTitle")}
            />
            <Aside>{t("installs.note")}</Aside>
            <NextLaunchNote names={["install_root"]} whenChanged />
          </>
        )
      },
      {
        id: "updates",
        label: t("system.titleUpdates"),
        glyph: "branch",
        value: <Value name="apply_title_update" />,
        heading: t("system.titleUpdates"),
        detail: (
          <>
            <p>{t("system.updates.detail")}</p>
            <Check name="apply_title_update" label={t("system.applyTitleUpdates")} />
            <Check name="allow_incompatible_title_update" label={t("system.allowOtherVersionUpdates")} />
            <NextLaunchNote names={["apply_title_update", "allow_incompatible_title_update"]} />
          </>
        )
      },
      {
        id: "discord",
        label: "Discord",
        glyph: "people",
        value: <Value name="discord" />,
        heading: "Discord",
        detail: (
          <>
            <p>{t("system.discord.detail")}</p>
            <Check name="discord" label={t("system.discord.share")} />
            <NextLaunchNote names={["discord"]} />
          </>
        )
      },
      {
        id: "logging",
        label: t("advanced.logging"),
        glyph: "doc",
        value: <Value name="log_level" options={LOG_LEVELS} />,
        heading: t("advanced.logging"),
        detail: (
          <>
            <p>{t("system.logging.detail")}</p>
            <Options name="log_level" title={t("advanced.logging")} options={LOG_LEVELS} />
            <Aside>{t("system.logging.note")}</Aside>
          </>
        )
      }
    ]
  };
}
