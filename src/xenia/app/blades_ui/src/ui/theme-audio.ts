import { useEffect, useRef } from "react";
import { SHOWN_EVENT } from "../native";
import { usePreferences } from "./preferences";
import { useAmbience } from "./theme-options";
import type { ThemePack } from "./theme-pack";
import { GAIN } from "./sound";

// Theme audio is embedded in the pack, independent of the downloadable
// navigation sound set. Respect the dashboard mute and volume controls.
export function useThemeAudio(pack: ThemePack) {
  const { theme, volume, sound } = usePreferences();
  const { enabled, track, density } = useAmbience(theme, pack);
  const variant = density.value === "normal" ? undefined : track?.density?.[density.value];
  const src = enabled && sound === "on" ? variant ?? track?.src : null;
  const position = useRef({ track, time: 0 });
  const visible = useRef(true);
  useEffect(() => {
    if (!src) return;

    const audio = new Audio(src);
    audio.loop = true;
    // Density mixes share a timeline so switching keeps the background in phase.
    if (track?.density && position.current.track === track) audio.currentTime = position.current.time;
    audio.volume = GAIN[volume] * .55;
    const sync = () => {
      if (document.hidden || !visible.current) audio.pause();
      else if (audio.paused) void audio.play().catch(() => {
        // A browser preview can require a real user gesture. Retry on input.
      });
    };
    const hide = () => { visible.current = false; sync(); };
    const show = () => { visible.current = true; sync(); };
    document.addEventListener("visibilitychange", sync);
    window.addEventListener("xenia-hidden", hide);
    window.addEventListener(SHOWN_EVENT, show);
    window.addEventListener("pointerdown", sync, true);
    window.addEventListener("keydown", sync, true);
    sync();
    return () => {
      position.current = { track, time: audio.currentTime };
      audio.pause();
      audio.removeAttribute("src");
      audio.load();
      document.removeEventListener("visibilitychange", sync);
      window.removeEventListener("xenia-hidden", hide);
      window.removeEventListener(SHOWN_EVENT, show);
      window.removeEventListener("pointerdown", sync, true);
      window.removeEventListener("keydown", sync, true);
    };
  }, [src, volume, track]);
}
