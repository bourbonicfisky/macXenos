import { useStarDensity, t, type ThemeModule } from "macxenos";
import { useThemeIntro } from "./intro";
import { CometCatScene } from "./scene";
import "./style.css";

function Opening() {
  useThemeIntro(true);
  return null;
}

function ShootingStars({ theme }: { theme: string }) {
  const density = useStarDensity(theme);
  return <div className="flex flex-wrap items-center gap-2 my-1" role="radiogroup" aria-label={t("themes.stars")}>
    <span>{t("themes.stars")}</span>
    {(["off", "low", "normal", "high"] as const).map((value, index) =>
      <button key={value} type="button" className="pref-option rounded-row px-3 py-1"
        role="radio" aria-checked={density.value === value} onClick={() => density.set(value)}>
        {[t("common.off"), "½×", "1×", "2×"][index]}
      </button>)}
  </div>;
}

export default { Scene: CometCatScene, Extra: Opening, Options: ShootingStars } satisfies ThemeModule;
