import { MenuPresentation } from "./menu-presentation";
import { useMenuBackground } from "./theme-options";
import { moduleFor, packFor } from "./theme-pack";
import type { FrameProps } from "./theme-module";
import { arriving } from "./tile-grid";
import { TileNav } from "./tile-nav";
import { useCallback, useEffect, useRef, useState } from "react";
import { Blade, BladeDef } from "./blade";
import { GlyphDefs, GlyphSet, type GlyphName } from "./glyph";
import { isDashboardKey } from "./keys";
import { MobileMenu } from "./mobile-menu";
import { getPreferences, usePreferences } from "./preferences";
import { loadSounds, playSound, switchSound } from "./sound";
import { toggleTheme } from "./theme";
import { getNative, send } from "../native";
import { showToast, Toast } from "./toast";
import { AllGames } from "./all-games";
import { Achievements } from "./achievements";
import { FolderEditor } from "./folder-editor";
import { InstalledContent } from "./installed-content";
import { Acknowledgements } from "./acknowledgements";
import { PicturePicker } from "./picture-picker";
import { TextureProgressBar } from "./texture-progress-bar";
import { TextureCacheManager } from "./texture-cache-manager";
import { TextureStorageNotice } from "./texture-storage-notice";
import { t } from "../i18n";

/**
 * The dashboard's mechanism, and only the mechanism: which blade is open, how
 * you get to another one, and where the rest stack. Blades you have passed fold
 * down the left edge, blades ahead down the right.
 */
const tileIcons: Record<string, GlyphName> = {
  home: "console", graphics: "monitor", controller: "pad", audio: "sound",
  profiles: "people", system: "gear", advanced: "sliders"
};

const plain = {};

export function BladeDeck({ blades }: { blades: BladeDef[] }) {
  const { theme } = usePreferences();
  const [active, setActive] = useState(0);
  const panel = useMenuBackground(theme);
  const pack = packFor(theme);
  const tiles = pack?.layout === "tiles";
  const look = moduleFor(theme);
  const { Frame = TileNav, Extra, glyphs = plain } = look;
  // A hub's tiles are always out: there is no strip to fold them into.
  const hub = !!look.hub;
  const [unfolded, setExpanded] = useState(() => !!location.hash.split("/")[1]);
  const expanded = hub || unfolded;
  const collapse = useCallback(() => {
    setExpanded(false);
    playSound("back");
  }, []);
  const expand = useCallback(() => {
    setExpanded(true);
    playSound("open");
  }, []);
  useEffect(() => {
    if (!tiles) setExpanded(false);
  }, [tiles]);
  useEffect(() => {
    if (!tiles) return;
    window.dispatchEvent(new Event("tile-change"));
    if (!expanded) document.querySelector<HTMLButtonElement>("[data-theme-nav] [aria-current]")?.focus({preventScroll:true});
  }, [tiles, expanded, active]);

  const current = Math.min(active, Math.max(0, blades.length - 1));
  const activeRef = useRef(0);
  activeRef.current = current;

  // If the open blade was removed (e.g. "Show Advanced tab" turned off while
  // viewing Advanced), fall back cleanly to the last remaining blade.
  useEffect(() => {
    if (active !== current) {
      setActive(current);
      if (blades[current]) {
        history.replaceState(null, "", `#${blades[current].id}`);
      }
    }
  }, [active, current, blades]);

  const open = useCallback(
    (index: number, updateHash = true) => {
      const next = Math.max(0, Math.min(index, blades.length - 1));
      // A blade sliding open swooshes; pushing past either end bumps.
      playSound(next === activeRef.current ? "bump" : switchSound(next));
      setActive(next);
      if (updateHash && window.location.hash.replace("#", "").split("/")[0] !== blades[next].id) {
        history.replaceState(null, "", `#${blades[next].id}`);
      }
    },
    [blades]
  );

  const step = useCallback((dir: -1 | 1, row: number) => {
    const next = activeRef.current + dir;
    // Past either end nothing opens, so nobody arrives.
    arriving.current = blades[next] ? { side: dir > 0 ? "left" : "right", row } : null;
    open(next);
  }, [open, blades]);

  // Preferences apply from the first render on (theme, motion), and the
  // sounds load up front only for people who have turned them on.
  useEffect(() => {
    if (getPreferences().sound === "on") void loadSounds();
  }, []);

  // Choosing a row, a pane button, the tray or a link inside a pane clicks.
  // Tabs and the day/night button have their own sounds.
  useEffect(() => {
    const onClick = (event: MouseEvent) => {
      const target = event.target as HTMLElement | null;
      if (target?.closest(".menu-row, .pane-button, .tray, .pane-link")) {
        playSound("select");
      }
    };
    document.addEventListener("click", onClick);
    return () => document.removeEventListener("click", onClick);
  }, []);

  // Deep links land on the right blade.
  useEffect(() => {
    let first = true;
    const fromHash = () => {
      const id = window.location.hash.replace("#", "").split("/")[0];
      const index = blades.findIndex((blade) => blade.id === id);
      if (index >= 0) {
        // A link inside the page (Support the work → #support) switches
        // blades; the initial deep link on page load stays quiet.
        if (!first && index !== activeRef.current) playSound(switchSound(index));
        setActive(index);
        if (location.hash.split("/")[1] && (!first || index !== activeRef.current)) setExpanded(true);
      }
      first = false;
    };
    fromHash();
    window.addEventListener("hashchange", fromHash);
    return () => window.removeEventListener("hashchange", fromHash);
  }, [blades]);

  // The open blade's hue washes the background field behind the deck.
  useEffect(() => {
    document.documentElement.dataset.tone = blades[current].tone;
    document.documentElement.style.setProperty("--category", String(current / Math.max(1, blades.length - 1)));
  }, [current, blades]);

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      // The key that opened the dashboard closes it too.
      const dashboardKey = String(getNative().cvars.preferences_key?.value ?? "F6");
      if (dashboardKey !== "none" && event.key === dashboardKey) {
        event.preventDefault();
        if (getNative().textureJob?.running) {
          playSound("bump");
          showToast(t("textures.pausedToastTitle"), t("textures.pausedToastDetail"));
          return;
        }
        send({ op: "close" });
        return;
      }
      // A pane may already have handled Back and closed its sub-menu.
      if (event.defaultPrevented || !isDashboardKey(event)) return;
      // An open sub-menu has ← and → for choosing (blade-menu.tsx).
      const inSubmenu = document.documentElement.dataset.submenu === "on";
      if (inSubmenu && (event.key === "ArrowLeft" || event.key === "ArrowRight")) return;
      if (tiles && !hub && !inSubmenu) {
        if (!expanded && (event.key === "ArrowDown" || event.key === "Enter" || event.key.toLowerCase() === "a")) {
          if (event.target instanceof Element && event.target.closest(".legend-toggle")) return;
          event.preventDefault();
          if (!event.repeat) expand();
          return;
        }
        if (expanded && (event.key === "Escape" || event.key.toLowerCase() === "b")) {
          event.preventDefault();
          if (!event.repeat) collapse();
          return;
        }
      }
      if (event.key === "ArrowLeft") {
        event.preventDefault();
        open(current - 1);
      } else if (event.key === "ArrowRight") {
        event.preventDefault();
        open(current + 1);
      } else if (event.key === "Escape" && !inSubmenu && !event.repeat) {
        // The keyboard has no Guide button: Escape at the top hides the
        // dashboard (in a sub-menu it goes back, like B).
        event.preventDefault();
        if (getNative().textureJob?.running) {
          playSound("bump");
          showToast(t("textures.pausedToastTitle"), t("textures.pausedToastDetail"));
          return;
        }
        playSound("back");
        send({ op: "close" });
      } else if ((event.key === "b" || event.key === "B") && !inSubmenu && !event.repeat) {
        // B at the top of a blade goes back to Home; on Home there is nowhere
        // further back.
        event.preventDefault();
        if (current === 0) playSound("bump");
        else open(0);
      } else if ((event.key === "y" || event.key === "Y") && !event.repeat) {
        // Y on the legend is day/night, so the Y key is too. Holding it
        // down flips once, not on every key repeat.
        toggleTheme();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [current, open, tiles, hub, expanded, expand, collapse]);

  const frame: FrameProps = {
    blades, current, expanded, icons: tileIcons, menu: pack?.menu, open, expand, collapse,
    toggle(index) {
      if (index !== current) open(index);
      if (index === current && expanded) collapse();
      else setExpanded(true);
    },
    hide() { playSound("back"); send({ op: "close" }); }
  };

  return (
    <GlyphSet.Provider value={glyphs}>
      <GlyphDefs />
      <Toast />
      {tiles && Extra && <Extra {...frame} />}

      {/* Below the rails' breakpoint the blades are a hamburger menu. */}
      <MobileMenu blades={blades} active={current} onOpen={open} />

      {tiles && <Frame {...frame} />}
      <MenuPresentation.Provider value={pack?.menu}>
        <div
          data-buttons={pack?.menu?.buttons}
          data-options={pack?.menu?.options}
          data-headings={pack?.menu?.headings}
          data-panel={tiles && panel.enabled}
          hidden={tiles && !expanded}
          className="deck relative z-1 flex h-dvh items-stretch px-[var(--field-inset)] py-0">
          {blades.map((blade, index) => (
            <Blade
              key={blade.id}
              look={look}
              step={step}
              tileMode={tiles ? (expanded ? "list" : "rail") : undefined}
              collapse={collapse}
              blade={blade}
              state={index === current ? "open" : "tab"}
              side={
                index === current ? "center" : index < current ? "left" : "right"
              }
              depth={Math.abs(index - current)}
              onOpen={() => open(index)}
            />
          ))}
        </div>
      </MenuPresentation.Provider>

      {/* Sub-blades wear their own colours, not the blade they open from. */}
      <AllGames tone="amber" />
      <Achievements tone="green" />
      <FolderEditor />
      <TextureCacheManager />
      <InstalledContent />
      <Acknowledgements />
      <PicturePicker tone="indigo" />
      <TextureProgressBar />
      <TextureStorageNotice />
    </GlyphSet.Provider>
  );
}
