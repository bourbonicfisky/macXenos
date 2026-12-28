import { useEffect, useState } from "react";
import { cosmicIcon as icon, isCosmic } from "./cosmic-avatar";
import { t } from "../i18n";
import { getNative, type Profile } from "../native";
import { showToast } from "./toast";

const key = (xuid: string) => "macxenos-achievement-cosmic-" + xuid;
const earned = new Map<string, number>();

function unlockTime(xuid: string) {
  if (!earned.has(xuid)) {
    let when = 0;
    try { when = Number(localStorage.getItem(key(xuid))); } catch { /* Session only. */ }
    earned.set(xuid, Number.isFinite(when) && when > 0 ? when : 0);
  }
  return earned.get(xuid)!;
}

// Watch confirmed profiles, including newly created and signed-out ones.
// Keep the award separate from the console's games and gamerscore.
export function useCosmicAchievement(profiles: Profile[]) {
  const [, refresh] = useState(0);
  useEffect(() => {
    let stale = false;
    for (const { xuid, gamertag, picture } of profiles) {
      if (unlockTime(xuid)) continue;
      const match = isCosmic(gamertag, picture);
      if (!match) continue;
      void Promise.resolve(match).then(matches => {
        if (!matches || stale || unlockTime(xuid)) return;
        const when = Math.floor(Date.now() / 1000);
        earned.set(xuid, when);
        try { localStorage.setItem(key(xuid), String(when)); } catch { /* Session only. */ }
        refresh(n => n + 1);
        if (getNative().cvars.show_achievement_notification?.value !== false) {
          showToast(t("achievements.unlockedTitle"), t("achievements.cosmic"), { icon });
        }
      });
    }
    return () => { stale = true; };
  }, [profiles]);

  return profiles.filter(p => p.slot >= 0 && unlockTime(p.xuid)).map(p => ({
    ...p, when: unlockTime(p.xuid), icon
  }));
}
