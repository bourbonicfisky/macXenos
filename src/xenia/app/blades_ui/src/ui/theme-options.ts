import { useSyncExternalStore } from "react";
import { nightId, type ThemePack } from "./theme-pack";

const options = new Map<string, string>();
const listeners = new Set<() => void>();
function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/** A choice kept for one theme, Day and Night together. The first value is the
    default. */
export function useThemeOption<T extends string>(theme: string, name: string, values: readonly T[]) {
  const key = "macxenos-" + name + "-" + nightId(theme);
  const value = useSyncExternalStore(subscribe, () => {
    if (!options.has(key)) {
      let stored = null;
      try { stored = localStorage.getItem(key); } catch { /* Use the default. */ }
      options.set(key, values.find(v => v === stored) ?? values[0]);
    }
    return options.get(key)! as T;
  });
  const set = (next: T) => {
    options.set(key, next);
    try {
      if (next === values[0]) localStorage.removeItem(key);
      else localStorage.setItem(key, next);
    } catch { /* Keep this session's choice when storage is unavailable. */ }
    listeners.forEach(listener => listener());
  };
  return { value, set };
}

function useSwitch(theme: string, name: string) {
  const { value, set } = useThemeOption(theme, name, ["off", "on"]);
  return { enabled: value === "on", toggle: () => set(value === "on" ? "off" : "on") };
}
export const useMenuBackground = (theme: string) => useSwitch(theme, "panel");
export function useAmbience(theme: string, pack?: ThemePack) {
  const scene = theme.startsWith("day:") ? "day" : "night";
  const alternate = scene === "day" && pack?.dayAmbience;
  const track = alternate || pack?.ambience;
  const setting = useSwitch(theme, alternate ? "day-ambience" : "ambience");
  const density = useThemeOption(theme, alternate ? "day-audio-density" : "audio-density", ["normal", "low", "high"]);
  return { ...setting, density, track: track?.scene === "both" || track?.scene === scene ? track : undefined };
}
export const useStarDensity = (theme: string) =>
  useThemeOption(theme, "meteors", ["normal", "off", "low", "high"]);
