import { Fragment, ReactNode, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { t } from "../i18n";
import { arriving, tileAtEdge, tileToward } from "./tile-grid";
import type { ThemeModule } from "./theme-module";
import type { GlyphName } from "./glyph";
import { DetailVisible, MenuRowContent } from "./menu-presentation";
import { isDashboardKey } from "./keys";
import { SHOWN_EVENT } from "../native";
import { playSound } from "./sound";

export type MenuItem = {
  id: string;
  label: string;
  glyph: GlyphName;
  /** Rows with an href navigate on select; rows without one only take focus. */
  href?: string;
  /** A current setting, shown at the right of the row (Preferences). */
  value?: ReactNode;
  /** What the right-hand pane shows while this row has focus. */
  heading: string;
  detail: ReactNode;
  /** Rows that do something when chosen (launch a game, hide the menu)
      instead of opening their pane's options. */
  onSelect?: () => void;
  /** Told when somebody goes into the pane, by A, a tap or a click in it;
      the cursor only resting on the row doesn't count. */
  onOpen?: () => void;
  /** A heading set above this row, starting a group ("Dashboard"). */
  section?: string;
  /** A picture in place of the glyph (a game's icon). */
  image?: string;
  /** The game's own dashboard pictures, or a player's (`icon`, small), for
      themes with tiles big enough. */
  art?: { tile?: string; back?: string; box?: string; icon?: string };
  /** Takes the feature spot above the pane while this row has focus (a
      game's art in place of the app icon). */
  feature?: ReactNode;
};

export type Tray = { label: string; href?: string; onSelect?: () => void };

/** Fired on a focused slider when ← or → steps it in a sub-menu; the slider
    (settings-controls.tsx) listens and moves by one step. */
export const ADJUST_EVENT = "blades-adjust";

type BladeMenuProps = {
  bladeId: string;
  items: MenuItem[];
  /** Sits above the detail pane, where the dashboard put the Xbox 360 logo. */
  feature?: ReactNode;
  /** Only the open blade's list answers the d-pad. */
  active: boolean;
  tiles: boolean;
  /** What the theme brings: rows as a hub's tiles, a place for the pane. */
  look: ThemeModule;
  collapse: () => void;
  step: (dir: -1 | 1, row: number) => void;
  /** Told when A opens a pane's sub-menu and B closes it, for the legend. */
  submenu: boolean;
  setSubmenu: (open: boolean) => void;
};

/** Below this width the list and pane can't sit side by side (the same
    breakpoint as the @min-[640px] column switch), so rows become accordions. */
const ACCORDION_BELOW = 640;

/**
 * The dashboard's one layout: a focus list on the left, and on the right a
 * pane describing whichever row the cursor is on. Every pane is rendered and
 * the unfocused ones are hidden, so all the copy is in the static HTML and
 * each row can point a screen reader at its own description.
 *
 * In a single column there is no "right", so each row opens its own pane
 * beneath it instead — an accordion, one row open at a time, the first to
 * start with. Rows that link somewhere still just go there.
 */
export function BladeMenu({
  bladeId,
  items,
  feature,
  active, tiles, look: { hub, Detail, detailFollows }, collapse, step,
  submenu, setSubmenu
}: BladeMenuProps) {
  const [focus, setFocus] = useState(0);
  const [narrow, setAccordion] = useState(false);
  const accordion = !tiles && narrow;
  const [expanded, setExpanded] = useState(0);
  useLayoutEffect(() => {
    if (!active) return;
    const index = accordion ? Math.max(0, expanded) : focus;
    document.documentElement.style.setProperty("--row", String(index / Math.max(1, items.length - 1)));
  }, [active, accordion, expanded, focus, items.length]);
  const rootRef = useRef<HTMLDivElement>(null);
  const listRef = useRef<HTMLUListElement>(null);
  const asideRef = useRef<HTMLDivElement>(null);
  // The pane stays at the top of the blade while a long list scrolls under
  // it (sticky), so a game's art and heading are never scrolled away; a pane
  // longer than the blade's scroll area scrolls on its own, inside it.
  const [asideHeight, setAsideHeight] = useState<number | undefined>(undefined);
  useLayoutEffect(() => {
    const scroller = asideRef.current?.closest<HTMLElement>(".blade-scroll");
    if (!scroller) return;
    const measure = () => {
      const style = getComputedStyle(scroller);
      const padding = parseFloat(style.paddingTop) + parseFloat(style.paddingBottom);
      setAsideHeight(Math.max(0, scroller.clientHeight - padding));
    };
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(scroller);
    return () => observer.disconnect();
    // A theme with a Detail of its own keeps the pane elsewhere.
  }, [Detail]);

  useLayoutEffect(() => {
    if (!active || !tiles) return;
    const row = listRef.current?.querySelector<HTMLElement>('[data-focused="true"]');
    if (submenu) {
      window.dispatchEvent(new Event("tile-change"));
      const pane = asideRef.current?.querySelector<HTMLElement>(".menu-detail:not([hidden])");
      const first = pane?.querySelector<HTMLElement>('button, a[href], input, [role="slider"]');
      const selected = first?.closest('[role="radiogroup"]')?.querySelector<HTMLElement>('[aria-checked="true"]');
      (selected ?? first ?? pane)?.focus({preventScroll:true});
      const scroller = asideRef.current?.closest(".blade-scroll");
      if (scroller) scroller.scrollTop = 0;
      (selected ?? first)?.scrollIntoView({block:"nearest"});
    } else {
      row?.focus({preventScroll:true});
      if (!hub) row?.scrollIntoView({block:"nearest"});
    }
    // In a window of its own the pane can be sent to another row directly.
  }, [tiles, Detail, hub, active, submenu, bladeId, detailFollows && submenu ? focus : -1]);

  const accordionRef = useRef(false);
  accordionRef.current = accordion;

  // Decided before paint, so a phone never shows the two-column markup
  // rearranging itself.
  useLayoutEffect(() => {
    const root = rootRef.current;
    if (!root) return;
    const measure = () => setAccordion(root.clientWidth < ACCORDION_BELOW);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(root);
    return () => observer.disconnect();
  }, []);

  // Taps click through the page-wide select sound (blade-deck.tsx); the
  // keyboard path plays its own.
  const toggleRow = (index: number) => {
    if (expanded !== index) items[index]?.onOpen?.();
    setExpanded((open) => (open === index ? -1 : index));
  };

  const focusRef = useRef(0);
  focusRef.current = focus;

  // The cursor moving to another row ticks, as it did on the dashboard.
  const focusRow = (index: number) => {
    if (index !== focusRef.current) playSound("focus");
    setFocus(index);
  };

  const layout = useMemo(() => hub ? hub.layout(items, bladeId === "home") : null, [hub, items, bladeId]);
  const pageWidth = hub?.pageWidth ?? 1, Tile = hub?.Tile;
  const pageStart = Math.floor((layout?.cells[focus]?.c ?? 0) / pageWidth) * pageWidth;
  function turnPage(direction: number) {
    if (!layout) return;
    const column = pageStart + (direction > 0 ? pageWidth : -1);
    const row = layout.cells[focus]?.r ?? 0;
    const index = layout.cells.findIndex(({ c, r, w, h }) => c <= column && column < c + w && r <= row && row < r + h);
    listRef.current?.querySelectorAll<HTMLElement>(".menu-row")[index]?.focus({ preventScroll: true });
  }
  useLayoutEffect(() => {
    const from = arriving.current;
    if (!layout || !active || !from) return;
    arriving.current = null;
    const index = tileAtEdge(layout.cells, layout.columns, from.side, from.row);
    focusRef.current = index;
    setFocus(index);
    listRef.current?.querySelectorAll<HTMLElement>(".menu-row")[index]?.focus({ preventScroll: true });
  }, [layout, active]);

  const submenuRef = useRef(false);
  submenuRef.current = submenu;

  // The legend swaps Select (A) for Back (B), and the deck leaves ← → to the
  // sub-menu while it is open (data-submenu on the root).
  useEffect(() => {
    if (!active) return;
    document.documentElement.dataset.submenu = submenu ? "on" : "off";
    return () => { document.documentElement.dataset.submenu = "off"; };
  }, [submenu, active]);

  const opened = active && submenu ? items[focus] : undefined;
  useEffect(() => opened?.onOpen?.(), [opened?.id]);

  // Leaving the blade closes its sub-menu.
  useEffect(() => {
    if (!active) setSubmenu(false);
  }, [active]);

  // Each time the app shows the dashboard: the cursor goes to the top (or to
  // a deep-linked row) and keyboard focus goes with it, so the two can't
  // drift apart when the rows changed while it was hidden.
  useEffect(() => {
    if (!active) return;
    const onShown = () => {
      const [blade, row] = window.location.hash.replace("#", "").split("/");
      const linked = blade === bladeId && row ? items.findIndex((item) => item.id === row) : -1;
      const index = Math.max(0, linked);
      setSubmenu(false);
      setFocus(index);
      setExpanded(index);
      window.requestAnimationFrame(() => {
        listRef.current?.querySelectorAll<HTMLElement>(".menu-row")[index]?.focus({ preventScroll: !!hub });
      });
    };
    window.addEventListener(SHOWN_EVENT, onShown);
    return () => window.removeEventListener(SHOWN_EVENT, onShown);
  }, [active, bladeId, items, hub]);

  // A deep link to a row (#controller/hotkeys) puts the cursor on it.
  useEffect(() => {
    if (!active) return;
    const [blade, row] = window.location.hash.replace("#", "").split("/");
    if (blade !== bladeId || !row) return;
    const index = items.findIndex((item) => item.id === row);
    if (index >= 0) {
      setFocus(index);
      setExpanded(index);
    }
  }, [active, bladeId, items]);

  /*
   * The d-pad, wherever keyboard focus happens to be:
   *
   *   list      ↑ ↓ walk the rows. A or Return goes where a row links, or
   *             opens the sub-menu of a pane that has options, buttons or
   *             links. ← → stay with the deck, for changing blade.
   *   sub-menu  The pane's controls in groups: each set of options is one
   *             group, any other button, link or checkbox its own. ↑ ↓ move
   *             between groups, landing on a group's current choice. ← →
   *             choose within a group (a Preferences option applies as it
   *             is reached), or step to the next group when it has only
   *             one control. A or Return presses; B or Escape goes back.
   */
  useEffect(() => {
    if (!active) return;

    const rows = () =>
      Array.from(listRef.current?.querySelectorAll<HTMLElement>(".menu-row") ?? []);
    const groups = () => {
      const pane = asideRef.current?.querySelector(".menu-detail:not([hidden])");
      const found: HTMLElement[][] = [];
      const seen = new Set<Element>();
      for (const control of pane?.querySelectorAll<HTMLElement>(
        'button:not([data-nav="skip"]), a[href], input, [role="slider"]'
      ) ?? []) {
        const radios = control.closest('[role="radiogroup"]');
        if (!radios) found.push([control]);
        else if (!seen.has(radios)) {
          seen.add(radios);
          found.push(Array.from(radios.querySelectorAll<HTMLElement>('[role="radio"]')));
        }
      }
      return found;
    };
    // Where a group is entered: its current choice, or its first control.
    const entry = (group: HTMLElement[]) =>
      group.find((c) => c.getAttribute("aria-checked") === "true") ?? group[0];
    const locate = (found: HTMLElement[][]) => {
      const current = document.activeElement as HTMLElement | null;
      for (let g = 0; g < found.length; g += 1) {
        const c = current ? found[g].indexOf(current) : -1;
        if (c >= 0) return { g, c };
      }
      return { g: -1, c: -1 };
    };
    const focusControl = (el: HTMLElement | undefined) => {
      if (!el) return;
      el.focus({ preventScroll: true });
      el.scrollIntoView({ block: "nearest" });
    };
    const toGroup = (found: HTMLElement[][], g: number) => {
      if (g < 0 || g >= found.length) {
        playSound("bump");
        return;
      }
      focusControl(entry(found[g]));
      playSound("focus");
    };

    const openSubmenu = () => {
      const found = groups();
      if (!tiles && found.length === 0) return false;
      setSubmenu(true);
      if (!tiles) focusControl(entry(found[0]));
      playSound("open");
      return true;
    };

    const closeSubmenu = () => {
      setSubmenu(false);
      if (!tiles) rows()[focusRef.current]?.focus();
      playSound("back");
    };

    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || !isDashboardKey(event)) return;
      const { key } = event;
      const isA = key === "a" || key === "A" || key === "Enter";
      const isB = key === "b" || key === "B" || key === "Escape";

      if (submenuRef.current) {
        if (isB) {
          event.preventDefault();
          closeSubmenu();
        } else if (key === "ArrowLeft" || key === "ArrowRight") {
          event.preventDefault();
          const found = groups();
          const { g, c } = locate(found);
          const step = key === "ArrowRight" ? 1 : -1;
          const current = document.activeElement as HTMLElement | null;
          if (current?.getAttribute("role") === "slider") {
            current.dispatchEvent(new CustomEvent(ADJUST_EVENT, { detail: step }));
            return;
          }
          if (g < 0) toGroup(found, 0);
          else if (found[g].length === 1) toGroup(found, g + step);
          else {
            const next = found[g][c + step];
            if (!next) {
              playSound("bump");
              return;
            }
            focusControl(next);
            // Let the user browse themes before changing the entire layout.
            if (next.getAttribute("role") === "radio" && !next.closest(".theme-picker")) next.click();
            else playSound("focus");
          }
        } else if (key === "ArrowUp" || key === "ArrowDown") {
          event.preventDefault();
          const found = groups();
          const { g, c } = locate(found);
          const delta = key === "ArrowDown" ? 1 : -1;
          const group = found[g];
          if (group?.[c]?.closest(".theme-list") && group[c+delta]) {
            focusControl(group[c+delta]);
            playSound("focus");
          } else if (delta < 0 && found[g-1]?.[0]?.closest(".theme-list")) {
            focusControl(found[g-1].at(-1));
            playSound("focus");
          } else toGroup(found,g+delta);
        } else if (isA) {
          event.preventDefault();
          const current = document.activeElement as HTMLElement | null;
          if (current && !current.matches('[role="radio"][aria-checked="true"]')) current.click();
        }
        return;
      }

      if (layout && key.startsWith("Arrow")) {
        event.preventDefault();
        const next = event.shiftKey ? -1 : tileToward(layout.cells, focusRef.current, key);
        if (next >= 0) rows()[next]?.focus({ preventScroll: true });
        else if (key === "ArrowLeft") step(-1, layout.cells[focusRef.current]?.r ?? 0);
        else if (key === "ArrowRight") step(1, layout.cells[focusRef.current]?.r ?? 0);
        else playSound("bump");
        return;
      }

      if (key === "ArrowDown" || key === "ArrowUp") {
        const found = rows();
        if (found.length === 0) return;
        const step = key === "ArrowDown" ? 1 : -1;
        const next = Math.max(0, Math.min(found.length - 1, focusRef.current + step));
        event.preventDefault();
        if (tiles && step < 0 && next === focusRef.current) {
          collapse();
          return;
        }
        if (next === focusRef.current) playSound("bump");
        found[next].focus();
        return;
      }

      if (isA) {
        // A focused tab, legend button or pane control keeps its own Return;
        // the A key presses it too. Only the list itself answers A here.
        const target = event.target as HTMLElement | null;
        const onList = !target || target === document.body || target.closest(".menu-row");
        if (!onList) {
          if (key !== "Enter" && target?.matches("button, a[href], input")) {
            event.preventDefault();
            target.click();
          }
          return;
        }
        event.preventDefault();
        const item = items[focusRef.current];
        if (item?.href) rows()[focusRef.current]?.click();
        else if (item?.onSelect) {
          playSound("select");
          item.onSelect();
        } else if (accordionRef.current) {
          toggleRow(focusRef.current);
          playSound("select");
        }
        else if (!openSubmenu()) playSound("bump");
      }
    };

    // Clicking away from an open sub-menu closes it quietly.
    const onPointer = (event: PointerEvent) => {
      if (tiles || !submenuRef.current) return;
      if (!asideRef.current?.contains(event.target as Node)) setSubmenu(false);
    };

    window.addEventListener("keydown", onKey);
    window.addEventListener("pointerdown", onPointer);
    return () => {
      window.removeEventListener("keydown", onKey);
      window.removeEventListener("pointerdown", onPointer);
    };
  }, [active, items, tiles, collapse, layout, step]);

  const detailId = (item: MenuItem) => `${bladeId}-${item.id}-detail`;

  const detail = (item: MenuItem, visible: boolean, open = visible) => (
    <article
      key={item.id}
      tabIndex={tiles ? -1 : undefined}
      id={detailId(item)}
      className="menu-detail grid content-start gap-[0.35em]"
      hidden={!visible}
      onClickCapture={item.onOpen}
    >
      {/* A pane with a place of its own has its title there. */}
      <h3 className="menu-detail-heading m-0" hidden={!!Detail && item.heading === item.label}>{item.heading}</h3>
      <div className="menu-detail-body grid gap-[0.7em]">
        <DetailVisible.Provider value={active && open && (!tiles || submenu)}>
          {item.detail}
        </DetailVisible.Provider>
      </div>
    </article>
  );

  const shownFeature = items[focus]?.feature ?? feature;
  const featureBlock = shownFeature ? (
    <div className="menu-feature grid justify-items-center pb-[clamp(10px,2dvh,20px)]">
      {shownFeature}
    </div>
  ) : null;

  const closeDetail = () => {
    setSubmenu(false);
    playSound("back");
  };
  const frame = (pane: ReactNode) => !Detail ? pane : createPortal(
    <Detail title={items[focus]?.label} shown={active && submenu} close={closeDetail}>{pane}</Detail>,
    document.body
  );

  return (
    <div
      ref={rootRef}
      className="grid flex-1 grid-cols-1 content-start gap-x-[clamp(16px,2.6%,40px)] gap-y-[clamp(18px,3dvh,32px)] @min-[640px]:grid-cols-[minmax(0,1.04fr)_minmax(0,1fr)]"
      data-level={tiles ? (submenu ? "detail" : "list") : undefined}
      data-accordion={accordion ? "on" : undefined}
    >
      {accordion ? featureBlock : null}

      <ul
        ref={listRef}
        className="menu-list m-0 grid list-none content-start p-0"
      >
        {items.map((item, index) => {
          const opens = accordion && !item.href && !item.onSelect;
          const open = opens && expanded === index;
          const shared = {
            className:
              "menu-row relative flex w-full items-center gap-[0.7em] rounded-row px-[0.5em] py-[clamp(6px,1.25dvh,13px)] text-left",
            "data-focused": (accordion ? open : index === focus) ? "true" : undefined,
            "aria-describedby": accordion ? undefined : detailId(item),
            onFocus: () => focusRow(index),
            // WebKit does not focus buttons on pointer activation. Keep
            // the row as the return target before an overlay takes focus.
            onClickCapture: tiles ? (event: React.MouseEvent<HTMLElement>) =>
              event.currentTarget.focus({preventScroll:true}) : undefined,
            // In an accordion the pointer doesn't move anything; a tap does.
            onMouseEnter: accordion || tiles ? undefined : () => focusRow(index)
          };
          const cell = layout?.cells[index];
          const inner = cell && Tile ? <Tile item={item} cell={cell} /> : <MenuRowContent item={item} opens={opens} />;

          return (
            <Fragment key={item.id}>
            {item.section && !cell ? (
              <li className="menu-section" aria-hidden="true">
                {item.section}
              </li>
            ) : null}
            <li className="menu-item" data-picture={cell && item.art && (item.art.tile || item.art.back || item.art.box) ? true : item.image ? "icon" : undefined}
              data-offpage={cell && (cell.c < pageStart || cell.c >= pageStart + pageWidth) || undefined}
              data-size={cell && (cell.w * cell.h > 2 ? "big" : cell.w > 1 ? "wide" : "small")}
              style={cell && { gridColumn: `${cell.c % pageWidth + 1} / span ${cell.w}`, gridRow: `${cell.r + 1} / span ${cell.h}` }}>
              {item.href ? (
                <a href={item.href} {...shared}>
                  {inner}
                </a>
              ) : (
                <button
                  type="button"
                  {...shared}
                  aria-expanded={opens ? open : undefined}
                  aria-controls={opens ? detailId(item) : undefined}
                  onClick={() => {
                    if (item.onSelect) item.onSelect();
                    else if (opens) toggleRow(index);
                    else {
                      focusRow(index);
                      if (tiles) setSubmenu(true);
                      else item.onOpen?.();
                    }
                  }}
                >
                  {inner}
                </button>
              )}
              {/* The pane stays rendered and folds to zero height when shut,
                  so opening and closing can animate (content.css); inert
                  keeps a shut pane out of the tab order and away from
                  screen readers. */}
              {opens ? (
                <div className="menu-collapse" data-open={open ? "true" : undefined} inert={!open}>
                  <div className="menu-collapse-inner">{detail(item, true, open)}</div>
                </div>
              ) : null}
            </li>
            </Fragment>
          );
        })}
      </ul>

      {active && layout && layout.columns > pageWidth && (
        <div className="tile-pager">
          <button disabled={!pageStart} aria-label={t("audio.previous")} onClick={() => turnPage(-1)}>‹</button>
          {pageStart / pageWidth + 1} / {layout.columns / pageWidth}
          <button disabled={pageStart + pageWidth >= layout.columns} aria-label={t("audio.next")} onClick={() => turnPage(1)}>›</button>
        </div>
      )}
      {accordion ? null : frame(
        <div
          ref={asideRef}
          className="menu-aside grid content-start gap-[clamp(10px,1.8dvh,18px)]"
          style={asideHeight && !Detail ? { maxHeight: asideHeight } : undefined}
          data-submenu={submenu ? "on" : undefined}
        >
          {!tiles && featureBlock}
          {items.map((item, index) => detail(item, index === focus))}
        </div>
      )}
    </div>
  );
}

/**
 * The long pill above the legend — the dashboard's "Open Tray". It is fixed
 * there, outside the scrolling content, so a long pane scrolls under nothing
 * and the pill never rides down into the legend.
 */
export function TrayPill({ tray }: { tray: Tray }) {
  const inner = (
    <>
      <span className="tray-knob grid shrink-0 place-items-center rounded-full" aria-hidden="true">
        <span className="tray-chevron" />
      </span>
      {tray.label}
    </>
  );
  const className =
    "tray relative flex items-center gap-[0.8em] rounded-full py-[0.45em] pr-6 pl-[0.45em]";
  return tray.href ? (
    <a href={tray.href} className={className}>
      {inner}
    </a>
  ) : (
    <button
      type="button"
      className={`${className} w-full cursor-pointer border-0 text-left`}
      onClick={tray.onSelect}
    >
      {inner}
    </button>
  );
}

/** A numbered run inside a description pane, for things done in order. */
export function Steps({ items }: { items: ReactNode[] }) {
  return (
    <ol className="m-0 grid list-none gap-[0.3em] p-0">
      {items.map((item, index) => (
        <li key={index} className="flex gap-[0.55em]">
          <span className="menu-step tabular-nums" aria-hidden="true">
            {index + 1}
          </span>
          <span>{item}</span>
        </li>
      ))}
    </ol>
  );
}

/** The dashboard's bulleted run inside a description pane. */
export function Bullets({ items }: { items: ReactNode[] }) {
  return (
    <ul className="m-0 grid list-none gap-[0.15em] p-0">
      {items.map((item, index) => (
        <li key={index} className="flex gap-[0.5em]">
          <span aria-hidden="true">•</span>
          <span>{item}</span>
        </li>
      ))}
    </ul>
  );
}
