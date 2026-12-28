import { useLayoutEffect, useRef } from "react";
import { SHOWN_EVENT, type FrameProps, useStarDensity, t, type ThemeModule } from "macxenos";
import { useThemeIntro } from "./intro";
import { CometCatScene } from "./scene";
import "./style.css";

function motionEnabled() {
  const { background, motion } = document.documentElement.dataset;
  return background !== "still" && motion !== "reduced" &&
    !window.matchMedia("(prefers-reduced-motion: reduce)").matches;
}

function Opening({ current, expanded }: FrameProps) {
  useThemeIntro(true);
  const previous = useRef(current);
  useLayoutEffect(() => {
    const direction = Math.sign(current-previous.current);
    previous.current = current;
    if (!expanded || !direction || !motionEnabled()) return;
    const panel = document.querySelector('.deck .blade[data-state="open"] .blade-inner');
    // The panel itself is moving, so avoid a second slide on its rows.
    panel?.querySelector(".menu-list")?.getAnimations().forEach(animation => {
      if (animation instanceof CSSAnimation && animation.animationName === "comet-back") animation.cancel();
    });
    const pan = panel?.animate([
      { translate: `${direction*3.2}vw 0`, opacity: .45 },
      { translate: "0 0", opacity: 1 }
    ], { duration: 320, easing: "cubic-bezier(.22,.68,.3,1)" });
    return () => pan?.cancel();
  }, [current,expanded]);

  useLayoutEffect(() => {
    let fades: Animation[] = [];
    const clear = () => {
      for (const fade of fades) fade.cancel();
      fades = [];
    };
    const show = () => {
      clear();
      if (!motionEnabled() || document.documentElement.dataset.intro) return;
      for (const element of document.querySelectorAll(".tile-nav, .tile-caption, .deck:not([hidden])")) {
        fades.push(element.animate([{ opacity: 0 }, { opacity: 1 }], {
          duration: 620, delay: 100, easing: "ease-in-out", fill: "backwards"
        }));
      }
    };
    // The first reveal belongs to the close-up in useThemeIntro.
    window.addEventListener(SHOWN_EVENT, show);
    window.addEventListener("keydown", clear, true);
    window.addEventListener("pointerdown", clear, true);
    return () => {
      clear();
      window.removeEventListener(SHOWN_EVENT, show);
      window.removeEventListener("keydown", clear, true);
      window.removeEventListener("pointerdown", clear, true);
    };
  }, []);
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
