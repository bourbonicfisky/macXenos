import { useLayoutEffect } from "react";

const seenKey = "macxenos-theme-intro-seen";

// First entry into the theme holds the close-up for 4s before pulling back.
// Subsequent launches and re-entries pull back and fade the UI in immediately
// without the pause. Never runs for Day/Night toggles, returning from a game,
// or deep links straight into a setting or library.
export function useThemeIntro(enabled: boolean) {
  useLayoutEffect(() => {
    const root = document.documentElement;
    if (!enabled || root.dataset.background !== "shifting" ||
        location.hash.includes("/") || document.querySelector('[aria-modal="true"]')) return;
    let seen = false;
    try { seen = localStorage.getItem(seenKey) === "1"; } catch { /* Session only. */ }
    const markSeen = () => {
      try { localStorage.setItem(seenKey, "1"); } catch { /* Ignore private mode. */ }
    };
    root.dataset.intro = "watch";
    let revealFrame = 0;
    let reveal = 0;
    let end = 0;
    const cleanup = () => {
      delete root.dataset.intro;
      cancelAnimationFrame(revealFrame);
      clearTimeout(reveal);
      clearTimeout(end);
      observer.disconnect();
      window.removeEventListener("keydown", skip, true);
      window.removeEventListener("pointerdown", skip, true);
      window.removeEventListener("hashchange", cleanup);
      window.removeEventListener("xenia-hidden", complete);
    };
    const complete = () => {
      markSeen();
      cleanup();
    };
    const skip = (event: Event) => {
      if (root.dataset.intro === "skip") return;
      markSeen();
      event.preventDefault();
      event.stopImmediatePropagation();
      cancelAnimationFrame(revealFrame);
      clearTimeout(reveal);
      clearTimeout(end);
      root.dataset.intro = "skip";
      end = window.setTimeout(complete, 180);
    };
    const observer = new MutationObserver(() => {
      if (document.querySelector('[aria-modal="true"]') || root.dataset.background === "still") cleanup();
    });
    observer.observe(document.getElementById("root")!, {childList:true});
    observer.observe(root, {attributeFilter:["data-background"]});
    if (seen) {
      // Commit the zoomed-in frame once, then pull back and fade UI in without pausing.
      revealFrame = requestAnimationFrame(() => {
        revealFrame = requestAnimationFrame(() => {
          if (root.dataset.intro === "watch") root.dataset.intro = "reveal";
        });
      });
      end = window.setTimeout(complete, 1700);
    } else {
      reveal = window.setTimeout(() => { root.dataset.intro = "reveal"; }, 4000);
      end = window.setTimeout(complete, 5600);
    }
    window.addEventListener("keydown", skip, true);
    window.addEventListener("pointerdown", skip, true);
    window.addEventListener("hashchange", cleanup);
    window.addEventListener("xenia-hidden", complete);
    return cleanup;
  }, [enabled]);
}
