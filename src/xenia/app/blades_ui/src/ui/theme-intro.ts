import { useLayoutEffect } from "react";

// Only play on first entry into the theme, never for a day/night switch,
// returning from a game, or a link straight into a setting or library.
export function useThemeIntro(enabled: boolean) {
  useLayoutEffect(() => {
    const root = document.documentElement;
    if (!enabled || root.dataset.background !== "shifting" ||
        location.hash.includes("/") || document.querySelector('[aria-modal="true"]')) return;
    root.dataset.intro = "watch";
    const finish = () => {
      delete root.dataset.intro;
      clearTimeout(reveal);
      clearTimeout(end);
      observer.disconnect();
      window.removeEventListener("keydown", skip, true);
      window.removeEventListener("pointerdown", skip, true);
      window.removeEventListener("hashchange", finish);
      window.removeEventListener("xenia-hidden", finish);
    };
    const skip = (event: Event) => {
      if (root.dataset.intro === "skip") return;
      event.preventDefault();
      event.stopImmediatePropagation();
      clearTimeout(reveal);
      clearTimeout(end);
      root.dataset.intro = "skip";
      end = window.setTimeout(finish, 180);
    };
    const observer = new MutationObserver(() => {
      if (document.querySelector('[aria-modal="true"]') || root.dataset.background === "still") finish();
    });
    observer.observe(document.getElementById("root")!, {childList:true});
    observer.observe(root, {attributeFilter:["data-background"]});
    const reveal = window.setTimeout(() => { root.dataset.intro = "reveal"; }, 4000);
    let end = window.setTimeout(finish, 5600);
    window.addEventListener("keydown", skip, true);
    window.addEventListener("pointerdown", skip, true);
    window.addEventListener("hashchange", finish);
    window.addEventListener("xenia-hidden", finish);
    return finish;
  }, [enabled]);
}
