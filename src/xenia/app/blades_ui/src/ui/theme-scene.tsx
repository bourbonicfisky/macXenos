import { SHOWN_EVENT } from "../native";
import { gorge } from "./gorge";
import { useStarDensity } from "./theme-options";
import { useThemeAudio } from "./theme-audio";
import { demo, newer, packId } from "./theme-pack";
import { cloudBank } from "./theme-weather";
import { aurora } from "./aurora";
import { createCat } from "./tuxedo-cat";
import { useEffect, useRef } from "react";
import type { ThemePack } from "./theme-pack";
import "./theme-scene.css";

export function ThemeScene({ pack, day }: { pack: ThemePack; day: boolean }) {
  useThemeAudio(pack);
  const density = useStarDensity(packId(pack)).value;
  const layers = day && pack.day ? pack.day : pack.layers;
  const curtainIndex = layers.findIndex(layer => layer.aurora);
  const valley = useRef<HTMLCanvasElement>(null);
  // Through 1.0.7 the demo used a full-frame foreground WebP for its perch.
  const last = layers[layers.length - 1];
  const legacyOak = !day && pack.name === demo && pack.character === "tuxedo-cat" &&
    !newer(pack.release, "1.0.7") && last?.image && !last.frames && last.box.join(",") === "0,0,100,100";
  const valleyIndex = legacyOak ? layers.length - 1 : layers.findIndex(layer => layer.gorge || layer.oak);
  const moonlit = !!(legacyOak || layers[valleyIndex]?.oak);
  const clouds = useRef<HTMLCanvasElement>(null);
  const cloudIndex = layers.findIndex(layer => layer.clouds);
  const curtains = useRef<HTMLCanvasElement>(null);
  const character = useRef<HTMLCanvasElement>(null);
  const scene = useRef<HTMLDivElement>(null);
  const syncRef = useRef<() => void>(() => {});
  useEffect(() => {
    const root = document.documentElement;
    const cat = character.current && createCat(character.current, day);
    const terrain = valley.current && gorge(valley.current, moonlit);
    const weather = clouds.current && cloudBank(clouds.current);
    const shimmer = curtains.current && aurora(curtains.current);
    let shown = true;
    const react = () => {
      if (shown && !document.hidden && root.dataset.background === "shifting") cat?.listen();
    };
    window.addEventListener("tile-change", react);
    let frame = 0, previous = 0, elapsed = 0;
    function animate(now: number) {
      if (now - previous >= 32) {
        elapsed += Math.min(100, now - previous) * (root.dataset.motion === "slow" ? .0006 : .001);
        previous = now;
        cat?.draw(elapsed);
        shimmer?.(elapsed);
        terrain?.draw(elapsed);
        weather?.draw(elapsed);
      }
      frame = requestAnimationFrame(animate);
    }
    cat?.draw(0);
    shimmer?.(0);
    weather?.draw(0);
    terrain?.draw(0);
    const animations: Animation[] = [];
    layers.forEach(({ frames, seconds, meteor }, i) => {
      const element = scene.current!.children[i] as HTMLElement;
      if (element.hidden || !frames) return;
      const framesForLayer = frames.map(([x, y, angle, opacity]) => ({
        transform: `translate(${x}%, ${y}%) rotate(${angle}deg)`, opacity
      }));
      const duration = seconds! * 1000;
      const targets = meteor ? Array.from(element.children) :
        [i === curtainIndex ? element.firstElementChild! : element];
      targets.forEach((target, index) => {
        animations.push(target.animate(framesForLayer, {
          duration, delay: index ? -duration/2 : 0, iterations: Infinity
        }));
      });
    });
    const sync = () => {
      const moving = shown && !document.hidden && root.dataset.background === "shifting";
      cancelAnimationFrame(frame);
      if (moving && (cat || shimmer || weather || terrain)) {
        previous = performance.now();
        frame = requestAnimationFrame(animate);
      }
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
      cancelAnimationFrame(frame);
      window.removeEventListener("tile-change", react);
      terrain?.dispose();
      weather?.dispose();
      cat?.dispose();
      observer.disconnect();
      document.removeEventListener("visibilitychange", sync);
      window.removeEventListener("xenia-hidden", hide);
      window.removeEventListener(SHOWN_EVENT, show);
      animations.forEach(a => a.cancel());
    };
  }, [pack, layers, day, curtainIndex, cloudIndex, valleyIndex, moonlit]);
  useEffect(() => { syncRef.current(); }, [density]);
  const firstMeteor = layers.findIndex(layer => layer.meteor);
  return <div className="theme-scene" ref={scene} aria-hidden="true">
    {layers.map(({ image, wing, sky, meteor, depth, box: [x, y, w, h], pivot: [px, py] = [50, 50] }, i) =>
      <div key={i} data-depth={depth} data-ridge={depth && x <= 0 && x + w >= 100 ? true : undefined} className={i === valleyIndex && !moonlit ? "river-sky" : wing ? "butterfly" : sky ? "galaxy" : undefined} style={{ position: "absolute",
        left: x + "%", top: y + "%", width: w + "%", height: h + "%",
        transformOrigin: depth ? "78% 88%" : px + "% " + py + "%" }}>
        {image && i !== valleyIndex && <img src={image} alt="" style={meteor ? {transformOrigin:"inherit"} : undefined}
          hidden={meteor && (density === "off" || (density === "low" && i !== firstMeteor))} />}
        {meteor && <img src={image} alt="" hidden={density !== "high"}
          style={{transformOrigin:"inherit", left: "-36%", top:"85%"}} />}
        {i === cloudIndex && <canvas className="cloud-bank" width={1024} height={384} ref={clouds} />}
        {i === valleyIndex && <canvas className={moonlit ? "moonlit-oak" : "gorge"} width={moonlit ? 2400 : 1600} height={moonlit ? 1350 : 900} ref={valley} />}
        {i === curtainIndex &&
          <canvas className="aurora" width={640} height={260} ref={curtains} />}
        {wing && <img src={image} alt="" />}
      </div>
    )}
    {pack.character === "tuxedo-cat" && <canvas ref={character} width={522} height={816}
      style={{ position: "absolute", left: "67.875%", top: "34.22%", width: "21.75%", height: "60.445%" }} />}
  </div>;
}
