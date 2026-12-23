import { SHOWN_EVENT } from "../native";
import { useStarDensity } from "./theme-options";
import { useEffect, useRef } from "react";
import type { ThemePack } from "./theme-pack";
import "./theme-scene.css";

/** The backdrop of a theme made only of pictures: its layers, back to front. */
export function ThemeScene({ theme, pack, day }: { theme: string; pack: ThemePack; day: boolean }) {
  const density = useStarDensity(theme).value;
  const layers = day && pack.day ? pack.day : pack.layers;
  const scene = useRef<HTMLDivElement>(null);
  const syncRef = useRef<() => void>(() => {});
  useEffect(() => {
    const root = document.documentElement;
    let shown = true;
    const animations: Animation[] = [];
    layers.forEach(({ frames, seconds, meteor }, i) => {
      const element = scene.current!.children[i] as HTMLElement;
      if (!frames) return;
      const keyframes = frames.map(([x, y, angle, opacity]) => ({
        transform: `translate(${x}%, ${y}%) rotate(${angle}deg)`, opacity
      }));
      const duration = seconds! * 1000;
      (meteor ? Array.from(element.children) : [element]).forEach((target, index) => {
        animations.push(target.animate(keyframes, {
          duration, delay: index ? -duration/2 : 0, iterations: Infinity
        }));
      });
    });
    const sync = () => {
      const moving = shown && !document.hidden && root.dataset.background === "shifting";
      for (const animation of animations) {
        animation.playbackRate = root.dataset.motion === "slow" ? 0.6 : 1;
        const target = (animation.effect as KeyframeEffect | null)?.target as HTMLElement | null;
        if (!moving || target?.hidden) animation.pause();
        else animation.play();
      }
    };
    syncRef.current = sync;
    const hide = () => { shown = false; sync(); };
    const show = () => { shown = true; sync(); };
    const observer = new MutationObserver(sync);
    observer.observe(root, { attributes: true, attributeFilter: ["data-background", "data-motion"] });
    document.addEventListener("visibilitychange", sync);
    window.addEventListener("xenia-hidden", hide);
    window.addEventListener(SHOWN_EVENT, show);
    sync();
    return () => {
      syncRef.current = () => {};
      observer.disconnect();
      document.removeEventListener("visibilitychange", sync);
      window.removeEventListener("xenia-hidden", hide);
      window.removeEventListener(SHOWN_EVENT, show);
      animations.forEach(a => a.cancel());
    };
  }, [layers]);
  useEffect(() => { syncRef.current(); }, [density]);
  const firstMeteor = layers.findIndex(layer => layer.meteor);
  return <div className="theme-scene" ref={scene} aria-hidden="true">
    {layers.map(({ image, wing, sky, meteor, depth, box: [x, y, w, h], pivot: [px, py] = [50, 50] }, i) =>
      <div key={i} data-depth={depth} data-ridge={depth && x <= 0 && x + w >= 100 ? true : undefined}
        className={wing ? "butterfly" : sky ? "galaxy" : undefined} style={{ position: "absolute",
          left: x + "%", top: y + "%", width: w + "%", height: h + "%",
          transformOrigin: depth ? "78% 88%" : px + "% " + py + "%" }}>
        <img src={image} alt="" style={meteor ? {transformOrigin:"inherit"} : undefined}
          hidden={meteor && (density === "off" || (density === "low" && i !== firstMeteor))} />
        {meteor && <img src={image} alt="" hidden={density !== "high"}
          style={{transformOrigin:"inherit", left: "-36%", top:"85%"}} />}
        {wing && <img src={image} alt="" />}
      </div>
    )}
  </div>;
}
