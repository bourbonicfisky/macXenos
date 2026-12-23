import type { ComponentType, ReactNode } from "react";
import type { BladeDef } from "./blade";
import type { MenuItem } from "./blade-menu";
import type { GlyphName, Glyphs } from "./glyph";
import type { Cell } from "./tile-grid";
import type { ThemeMenu, ThemePack } from "./theme-pack";

/* ==========================================================================
   What a theme can bring. The dashboard keeps the menus: it makes every
   category, row, value and action, in the reader's language, and hands them to
   the theme. A theme fills in as many of the places below as it likes, and the
   dashboard does the rest itself. THEMES.md describes each for theme authors.

   Themes never import the dashboard's files. They get everything through
   theme-api.ts, whose version is API.
   ========================================================================== */

/** Raised when a change to this file or theme-api.ts would break a theme. */
export const API = 1;

/** The categories and what can be done with them, for a theme that draws its
    own way around them. */
export type FrameProps = {
  blades: BladeDef[];
  current: number;
  /** Whether the current category's rows are showing. */
  expanded: boolean;
  /** Each category's pictogram, by its id. */
  icons: Record<string, GlyphName>;
  menu?: ThemeMenu;
  open(index: number): void;
  expand(): void;
  collapse(): void;
  /** What choosing a category does: open it, or fold the open one away. */
  toggle(index: number): void;
  /** Closes the dashboard. */
  hide(): void;
};

/** Rows laid out as tiles in two directions, always showing. */
export type Hub = {
  /** Columns in one screenful; more tiles go on further pages. */
  pageWidth: number;
  layout(items: MenuItem[], home: boolean): { cells: Cell[]; columns: number };
  Tile: ComponentType<{ item: MenuItem; cell: Cell }>;
};

export type ThemeModule = {
  /** The backdrop, instead of the pack's picture layers. */
  Scene?: ComponentType<{ theme: string; pack: ThemePack; day: boolean }>;
  /** The scene goes from Day to Night itself instead of being made again. */
  lasting?: boolean;
  /** Instead of the strip of categories. Mark the element holding the
      category buttons with data-theme-nav. */
  Frame?: ComponentType<FrameProps>;
  /** Beside the frame: an opening, say. */
  Extra?: ComponentType<FrameProps>;
  /** Pictograms of the theme's own. */
  glyphs?: Glyphs;
  hub?: Hub;
  /** A place of its own for the chosen row's settings, instead of the list's. */
  Detail?: ComponentType<{ title: string; shown: boolean; close(): void; children: ReactNode }>;
  /** The rows stay in reach while Detail is open. */
  detailFollows?: boolean;
  /** For the panels that slide over the dashboard. */
  panel?: { drag?: React.PointerEventHandler<HTMLElement>; Controls?: ComponentType<{ close(): void }> };
  /** Rows of the theme's own, after Theme on the System blade. */
  rows?: () => MenuItem[];
  /** The theme's own settings, on the Theme pane. */
  Options?: ComponentType<{ theme: string }>;
  /** Something to ask the first time. Shows `children` when there is nothing. */
  Prompt?: ComponentType<{ theme: string; name: string; children: ReactNode }>;
  /** The Mac's own two sounds instead of the dashboard's; text for the Sound pane. */
  macSounds?: () => string;
};

let api: unknown;
/** Called once, before any theme is used (main.tsx). */
export function provideApi(value: unknown) { api = value; }

const modules = new WeakMap<ThemePack, ThemeModule | null>();

/** A pack's module, run the first time it is asked for; null if it will not run.
    Only packs whose signature was checked have code (theme-pack.ts). */
export function runModule(pack: ThemePack): ThemeModule | null {
  if (!pack.code) return {};
  if (!modules.has(pack)) {
    let made: ThemeModule | null = null;
    try {
      if (!api) throw Error("too early");
      made = new Function("macxenos", pack.code)(api) as ThemeModule;
      if (!made || typeof made !== "object") throw Error("nothing in it");
    } catch (error) {
      console.error(`Theme ${pack.name} did not start`, error);
      made = null;
    }
    modules.set(pack, made);
  }
  return modules.get(pack)!;
}
/** After a theme has failed while drawing: not again until the next launch. */
export function retireModule(pack: ThemePack) { modules.set(pack, null); }
