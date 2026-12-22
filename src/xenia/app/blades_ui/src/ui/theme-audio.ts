import { useEffect } from "react";
import { SHOWN_EVENT } from "../native";
import { usePreferences } from "./preferences";
import { useAmbience } from "./theme-options";
import type { ThemePack } from "./theme-pack";
import { GAIN } from "./sound";

// Theme audio is embedded in the pack, independent of the downloadable
// navigation sound set. Respect the dashboard mute and volume controls.
export function useThemeAudio(pack: ThemePack) {
  const { theme, volume, sound } = usePreferences();
  const { enabled, track } = useAmbience(theme, pack);
  const src = enabled && sound === "on" ? track?.src : null;
  useEffect(() => {
    if (!src) return;
    let shown = true;
    const audio = new Audio(src);
    audio.loop = true;
    audio.volume = GAIN[volume] * .55;
    const sync = () => {
      if (document.hidden || !shown) audio.pause();
      else if (audio.paused) void audio.play().catch(() => {
        // A browser preview can require a real user gesture. Retry on input.
      });
    };
    const hide = () => { shown = false; sync(); };
    const show = () => { shown = true; sync(); };
    document.addEventListener("visibilitychange", sync);
    window.addEventListener("xenia-hidden", hide);
    window.addEventListener(SHOWN_EVENT, show);
    window.addEventListener("pointerdown", sync, true);
    window.addEventListener("keydown", sync, true);
    sync();
    return () => {
      audio.pause();
      audio.removeAttribute("src");
      audio.load();
      document.removeEventListener("visibilitychange", sync);
      window.removeEventListener("xenia-hidden", hide);
      window.removeEventListener(SHOWN_EVENT, show);
      window.removeEventListener("pointerdown", sync, true);
      window.removeEventListener("keydown", sync, true);
    };
  }, [src, volume]);
}
