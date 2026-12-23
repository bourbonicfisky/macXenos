// Runs a scene only while it can be seen and is meant to move: not with the
// dashboard hidden or a game running, nor with Background still. Slow animation
// slows the clock.
import { SHOWN_EVENT } from "../native";
import { pacer } from "./performance";

export function sceneClock(draw: (seconds: number, level: number) => void, { fps = 30, opened }: {
  fps?: number;
  /** The dashboard has been opened again. */
  opened?: () => void;
} = {}) {
  const root = document.documentElement, pace = pacer(fps);
  let shown = true, frame = 0, elapsed = 0;
  const moving = () => shown && !document.hidden && root.dataset.background === "shifting";
  const tick = (now: number) => {
    const passed = pace.due(now);
    if (passed) {
      elapsed += passed * (root.dataset.motion === "slow" ? .0006 : .001);
      draw(elapsed, pace.level);
    }
    frame = requestAnimationFrame(tick);
  };
  const sync = () => {
    cancelAnimationFrame(frame);
    if (!moving()) return;
    pace.restart(performance.now());
    frame = requestAnimationFrame(tick);
  };
  const hide = () => { shown = false; sync(); };
  const show = () => {
    // Only an opening counts: the app may say so twice.
    if (!shown) opened?.();
    shown = true;
    sync();
  };
  const observer = new MutationObserver(sync);
  observer.observe(root, { attributes: true, attributeFilter: ["data-background", "data-motion"] });
  document.addEventListener("visibilitychange", sync);
  window.addEventListener("xenia-hidden", hide);
  window.addEventListener(SHOWN_EVENT, show);
  draw(0, 1);
  sync();
  return {
    moving,
    dispose() {
      cancelAnimationFrame(frame);
      observer.disconnect();
      document.removeEventListener("visibilitychange", sync);
      window.removeEventListener("xenia-hidden", hide);
      window.removeEventListener(SHOWN_EVENT, show);
    }
  };
}
