import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode
} from "react";
import { formatTime, t } from "../i18n";
import { SHOWN_EVENT, useNative } from "../native";
import type { BladeTone } from "./blade";
import { usePreferences } from "./preferences";
import { moduleFor } from "./theme-pack";
import { isDashboardKey } from "./keys";
import { LegendStack, type LegendEntry } from "./legend";
import { TabLabel } from "./tab-label";
import { playSound } from "./sound";

/**
 * A sub-blade: a list that slides out over the dashboard, as the 360's game
 * library and its system lists did. It comes from the left (All Games) or
 * from the right (Game Folders), dims the dashboard behind it, carries its
 * own tab with the signed-in player on it and a clock in its header, and
 * owns the keys while it is open: ↑ ↓ move, A chooses, B goes back, and X
 * and Y are the list's own when it has a use for them (Y never changes day
 * and night here, as it does on the blades).
 */

// --- Which one is open ------------------------------------------------------------

export type SubBladeId =
  | "all-games"
  | "game-folders"
  | "gamer-picture"
  | "acknowledgements"
  | "texture-cache"
  | "installed-content"
  | "achievements";

const HASH_SUB_BLADES: readonly SubBladeId[] = [
  "all-games",
  "game-folders",
  "acknowledgements",
  "texture-cache",
  "installed-content",
  "achievements"
];

let openId: SubBladeId | null = null;
const listeners = new Set<() => void>();
const emit = () => listeners.forEach((listener) => listener());

export function openSubBlade(id: SubBladeId) {
  if (openId === id) return;
  openId = id;
  emit();
}

export function closeSubBlade() {
  openId = null;
  if (typeof window !== "undefined") {
    const hash = window.location.hash.replace("#", "").split("/")[0] as SubBladeId;
    if (HASH_SUB_BLADES.includes(hash)) {
      history.replaceState(null, "", "#home");
    }
  }
  emit();
}

export function useSubBladeOpen(id: SubBladeId) {
  return useSyncExternalStore(
    (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    () => openId === id,
    () => false
  );
}

// A deep link opens one too (#all-games, #game-folders, #acknowledgements, #installed-content, #achievements[/TITLE_ID]).
if (typeof window !== "undefined") {
  const fromHash = () => {
    const id = window.location.hash.replace("#", "").split("/")[0] as SubBladeId;
    if (HASH_SUB_BLADES.includes(id)) openSubBlade(id);
  };
  window.addEventListener("hashchange", fromHash);
  window.setTimeout(fromHash, 0);
}

function useClock() {
  const format = () => formatTime(new Date());
  const [now, setNow] = useState(format);
  useEffect(() => {
    const timer = window.setInterval(() => setNow(format()), 15_000);
    return () => window.clearInterval(timer);
  }, []);
  return now;
}

// --- The frame ----------------------------------------------------------------------

/** The blades' slide (tokens.css --slide, longer for slow motion): leaving
    takes exactly as long as arriving, so going back is the same slide run in
    reverse rather than a cut. */
function slideMs(): number {
  const value = getComputedStyle(document.documentElement).getPropertyValue("--slide").trim();
  const ms = value.endsWith("ms") ? parseFloat(value) : parseFloat(value) * 1000;
  return Number.isFinite(ms) ? ms : 520;
}

export type RowProps = {
  ref: (element: HTMLButtonElement | null) => void;
  className: string;
  "data-focused": "true" | undefined;
  onMouseEnter: () => void;
  onFocus: () => void;
  onClick: () => void;
};

type SubBladeProps = {
  id: SubBladeId;
  side: "left" | "right";
  /** The blade's own colour, or "metal": the brushed silver of the
      console's system sub-blades (Profile, Settings). */
  tone: BladeTone | "metal";
  title: string;
  /** What the tab reads, when not the signed-in player's gamertag. */
  tabLabel?: string;
  count: number;
  /** A, Return or a click on row `index`. */
  onActivate: (index: number) => void;
  /** X, when the list has a use for it. */
  onX?: () => void;
  /** Y, when the list has a use for it (day and night stay with the
      blades either way). */
  onY?: () => void;
  /** Called whenever the highlighted row changes. */
  onFocusChange?: (index: number) => void;
  /** Starting over (a new sort order, another level of the list) at
      `resetFocus`, the first row unless given. */
  resetKey?: unknown;
  resetFocus?: number;
  /** A grid of tiles rather than a list: ← → move along a row and ↑ ↓
      between rows, as many tiles across as the layout fits. */
  grid?: boolean;
  /** B, before the sub-blade closes: true when handled (a level back). */
  onBack?: () => boolean;
  /** Optional custom vertical navigation (e.g. All Games smart large-library
      letter jumping). Return a target index to jump there (caller plays its
      own sound), "suppress" to pace/absorb a held repeat, or null for normal
      single-step movement. */
  onVerticalStep?: (dir: -1 | 1, focus: number, step: number, repeat: boolean) => number | "suppress" | null;
  /** Called when ArrowUp / ArrowDown (or controller up/down) is released. */
  onVerticalRelease?: () => void;
  /** Extra right inset inside the scroll container to clear a right-edge rail. */
  reserveRightRail?: boolean;
  /** Non-scrolling overlay anchored to the list viewport (e.g. Smart Scroll HUD & rail). */
  overlay?: (jumpTo: (index: number, align?: ScrollLogicalPosition) => void, focus: number) => ReactNode;
  legend: (focus: number) => { left: LegendEntry[]; right: LegendEntry[] };
  empty?: ReactNode;
  children: (rowProps: (index: number) => RowProps, focus: number) => ReactNode;
};

export function SubBlade({
  id,
  side,
  tone,
  title,
  tabLabel,
  count,
  onActivate,
  onX,
  onY,
  onFocusChange,
  resetKey,
  resetFocus = 0,
  grid = false,
  onBack,
  onVerticalStep,
  onVerticalRelease,
  reserveRightRail = false,
  overlay,
  legend,
  empty,
  children
}: SubBladeProps) {
  const open = useSubBladeOpen(id);
  const { panel } = moduleFor(usePreferences().theme);
  const { profiles } = useNative();
  const clock = useClock();
  const [focus, setFocusState] = useState(0);
  // Mounted while open and while sliding away.
  const [shown, setShown] = useState(false);
  const [entered, setEntered] = useState(false);
  const [moreBelow, setMoreBelow] = useState(false);
  const scrollRef = useRef<HTMLDivElement>(null);
  const rowRefs = useRef<(HTMLButtonElement | null)[]>([]);
  const returnFocus = useRef<HTMLElement | null>(null);
  const pendingScrollAlign = useRef<ScrollLogicalPosition>("nearest");
  const player = profiles.find((profile) => profile.slot === 0);

  const clamped = Math.min(focus, Math.max(count - 1, 0));
  const setFocus = (index: number) => {
    setFocusState(index);
    onFocusChange?.(index);
  };

  // Slide in on open; slide out, then unmount, on close.
  useEffect(() => {
    if (open) {
      window.dispatchEvent(new Event("tile-change"));
      returnFocus.current = document.activeElement as HTMLElement | null;
      setFocus(0);
      setShown(true);
      const frame = window.requestAnimationFrame(() =>
        window.requestAnimationFrame(() => setEntered(true))
      );
      return () => window.cancelAnimationFrame(frame);
    }
    setEntered(false);
    // Unmounted once it is fully off screen. Reduced motion has no slide, so
    // this is a timer rather than a wait for transitionend.
    const timer = window.setTimeout(() => {
      setShown(false);
      returnFocus.current?.focus({ preventScroll: true });
    }, slideMs() + 40);
    return () => window.clearTimeout(timer);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  useEffect(() => {
    if (open) setFocus(resetFocus);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [resetKey]);

  // The highlighted row has focus and stays in view.
  useLayoutEffect(() => {
    if (!open || !shown) return;
    const row = rowRefs.current[clamped];
    row?.focus({ preventScroll: true });
    const align = pendingScrollAlign.current;
    pendingScrollAlign.current = "nearest";
    row?.scrollIntoView({ block: align });
  }, [open, shown, clamped, resetKey, count]);

  // Showing the dashboard again puts focus back on this list, not the blade.
  useEffect(() => {
    if (!open) return;
    const onShown = () =>
      window.setTimeout(() => rowRefs.current[clamped]?.focus({ preventScroll: true }), 0);
    window.addEventListener(SHOWN_EVENT, onShown);
    return () => window.removeEventListener(SHOWN_EVENT, onShown);
  }, [open, clamped]);

  const back = () => {
    playSound("back");
    if (onBack?.()) return;
    closeSubBlade();
  };
  // Tiles across, in a grid: those on the first tile's line.
  const columns = () => {
    if (!grid) return 1;
    const tiles = rowRefs.current.slice(0, count);
    const top = tiles[0]?.offsetTop;
    const across = tiles.filter((tile) => tile && tile.offsetTop === top).length;
    return Math.max(1, across);
  };
  const move = (to: number) => {
    const next = Math.max(0, Math.min(to, count - 1));
    playSound(next === clamped ? "bump" : "focus");
    setFocus(next);
  };
  const jumpTo = (to: number, align: ScrollLogicalPosition = "start") => {
    if (!count) return;
    const next = Math.max(0, Math.min(to, count - 1));
    pendingScrollAlign.current = align;
    setFocus(next);
    // If already focused on this exact index, still align it into view.
    if (next === clamped) {
      pendingScrollAlign.current = "nearest";
      rowRefs.current[next]?.scrollIntoView({ block: align });
    }
  };

  // While it is open the list has the keys (and the pad, which arrives as
  // keys): ← and → don't change blade underneath it.
  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => {
      if (!isDashboardKey(event)) return;
      const key = event.key;
      let handled = true;
      const step = columns();
      if (key === "ArrowUp" || key === "ArrowDown") {
        const dir: -1 | 1 = key === "ArrowUp" ? -1 : 1;
        const custom = onVerticalStep?.(dir, clamped, step, event.repeat);
        if (custom === "suppress") {
          // Paced letter mode: absorb rapid repeats without moving or playing sound.
        } else if (typeof custom === "number") {
          jumpTo(custom, "start");
        } else {
          move(clamped + dir * step);
        }
      } else if (grid && key === "ArrowLeft") move(clamped - 1);
      else if (grid && key === "ArrowRight") move(clamped + 1);
      else if (key === "PageUp") move(clamped - 6 * step);
      else if (key === "PageDown") move(clamped + 6 * step);
      else if (key === "Home") move(0);
      else if (key === "End") move(count - 1);
      else if (key === "y" || key === "Y") {
        // Day and night belong to the blades; here Y is the list's own, if
        // it has a use for it.
        if (!event.repeat) onY?.();
      } else if (key === "ArrowLeft" || key === "ArrowRight") {
        // Nothing beside this list.
      } else if ((key === "Enter" || key === "a" || key === "A" || key === " ") && !event.repeat) {
        if (count) {
          playSound("select");
          onActivate(clamped);
        } else playSound("bump");
      } else if ((key === "b" || key === "B" || key === "Escape") && !event.repeat) back();
      else if ((key === "x" || key === "X") && !event.repeat) onX?.();
      else handled = false; // The dashboard key passes on.
      if (handled) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    };
    const onKeyUp = (event: KeyboardEvent) => {
      if (event.key === "ArrowUp" || event.key === "ArrowDown") {
        onVerticalRelease?.();
      }
    };
    window.addEventListener("keydown", onKey, { capture: true });
    window.addEventListener("keyup", onKeyUp, { capture: true });
    return () => {
      window.removeEventListener("keydown", onKey, { capture: true });
      window.removeEventListener("keyup", onKeyUp, { capture: true });
    };
  });

  const updateMore = () => {
    const element = scrollRef.current;
    setMoreBelow(!!element && element.scrollTop + element.clientHeight < element.scrollHeight - 4);
  };
  useEffect(updateMore, [shown, count, clamped, resetKey]);

  if (!shown) return null;

  const rowProps = (index: number): RowProps => ({
    ref: (element) => {
      rowRefs.current[index] = element;
    },
    // Grid tiles; else rows: metal rows are square, on grooves, the
    // coloured ones rounded like the blades' rows.
    className: grid
      ? "subblade-tile relative block"
      : `menu-row subblade-row relative grid w-full items-center gap-x-[0.7em] ${
          tone === "metal" ? "" : "rounded-row "
        }px-[0.4em] py-[clamp(4px,0.8dvh,8px)] text-left`,
    "data-focused": index === clamped ? "true" : undefined,
    onMouseEnter: () => {
      if (index !== clamped) setFocus(index);
    },
    onFocus: () => {
      if (index !== clamped) setFocus(index);
    },
    onClick: () => onActivate(index)
  });
  const { left, right } = legend(clamped);
  // Content sits clear of the screen edge on the open side and of the tab
  // on the other.
  // The tab bows in over the sheet by --bow at mid-height, so that side
  // keeps clear of it too.
  const inset =
    side === "left"
      ? "pr-[calc(var(--pad)+var(--bow))] pl-[calc(var(--pad)+var(--field-inset))]"
      : "pl-[calc(var(--pad)+var(--bow))] pr-[calc(var(--pad)+var(--field-inset))]";
  const scrollInset =
    reserveRightRail && side === "left"
      ? "pr-[calc(var(--pad)+var(--bow)+2.4em)] pl-[calc(var(--pad)+var(--field-inset))]"
      : inset;

  return (
    <div className="subblade-layer fixed inset-0 z-40" data-entered={entered || undefined}>
      <div className="subblade-dim absolute inset-0" onClick={back} aria-hidden="true" />
      <section
        className="subblade absolute inset-y-0"
        data-side={side}
        data-tone={tone}
        role="dialog"
        aria-modal="true"
        aria-label={title}
      >
        <span className="subblade-shadow pointer-events-none absolute inset-0" aria-hidden="true">
          <span className="blade-skin blade-skin--panel subblade-skin absolute inset-y-0" />
        </span>

        <div className="subblade-inner absolute inset-y-0 grid grid-rows-[auto_minmax(0,1fr)_auto]">
          <header
            className={`blade-head flex min-h-[clamp(64px,12.5dvh,128px)] items-end justify-between gap-4 pb-[clamp(8px,1.6dvh,16px)] ${inset}`}
            onPointerDown={panel?.drag}
          >
            {panel?.Controls && <panel.Controls close={back} />}
            <h2 className="m-0 text-[clamp(1.5rem,4.1dvh,2.6rem)] leading-none font-normal tracking-[0.01em]">
              {title}
            </h2>
            <span className="tile-owner">{tabLabel ?? player?.gamertag}</span>
            <span className="subblade-clock text-[clamp(1rem,2.8dvh,1.6rem)] leading-none">{clock}</span>
          </header>

          <div className="subblade-body relative min-h-0">
            <div
              ref={scrollRef}
              onScroll={updateMore}
              className={`subblade-scroll relative h-full overflow-y-auto pt-[clamp(8px,1.4dvh,14px)] pb-[clamp(8px,1.6dvh,16px)] text-[clamp(1.02rem,3dvh,1.7rem)] leading-[1.25] [overscroll-behavior:contain] ${scrollInset}`}
            >
              {count === 0 && empty ? <p className="subblade-empty m-0 py-[1em]">{empty}</p> : null}
              {children(rowProps, clamped)}
            </div>
            {overlay?.(jumpTo, clamped)}
          </div>

          <footer
            className={`blade-legend relative flex min-h-[clamp(64px,16.5dvh,170px)] items-center justify-between gap-4 pt-[clamp(8px,1.6dvh,16px)] pb-[clamp(12px,3.4dvh,32px)] text-[clamp(0.9rem,2.6dvh,1.4rem)] ${inset}`}
          >
            {/* More below: the dashboard's small arrow under the list. */}
            {moreBelow ? (
              <span
                className={`subblade-more-arrow absolute top-[0.45em] ${
                  side === "left" ? "right-[calc(var(--pad)+0.35em)]" : "right-[calc(var(--pad)+var(--field-inset)+0.35em)]"
                }`}
                aria-hidden="true"
              />
            ) : null}
            {/* Kept even when empty, so B and A stay at the right. */}
            <span>
              <LegendStack side="left" entries={left} />
            </span>
            <LegendStack
              side="right"
              entries={right.map((entry) => (entry.button === "b" && !entry.onClick ? { ...entry, onClick: back } : entry))}
            />
          </footer>
        </div>

        {/* The sub-blade's tab is a blade tab: the same ribbon, the same
            highlight (the folder-tab profile measured off the console) and
            the same curved label, built from the blades' own parts. It
            reads as the open blade's tab, mirrored when the sub-blade comes
            from the left (data-bend, as on the rails). It lies over the
            sheet's header and legend bars, which run in under its curve. */}
        <span
          className="subblade-tab absolute inset-y-0"
          data-bend={side === "right" ? "left" : "right"}
          aria-hidden="true"
        >
          <span className="blade-shadow blade-shadow--tab pointer-events-none absolute inset-0">
            <span className="blade-skin blade-skin--tab absolute inset-0" />
            <span className="blade-ribbon absolute inset-0">
              <span className="blade-skin blade-skin--gloss absolute inset-0" />
            </span>
          </span>
          <span className="blade-tab relative flex h-full items-start pt-[21.5dvh] pb-8 text-[clamp(1.05rem,3.2dvh,2.1rem)] font-normal tracking-[0.01em]">
            <TabLabel id={`sub-${id}`} label={tabLabel ?? player?.gamertag ?? ""} side={side === "right" ? "center" : "right"} />
          </span>
        </span>
      </section>
    </div>
  );
}
