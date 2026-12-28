// Everything a theme may use, as the module "macxenos". Themes are built and
// released apart from the app, so what is here has to stay: add freely, but
// changing or removing something means a new API number (ui/theme-module.ts).
import * as React from "react";
import * as jsx from "react/jsx-runtime";
import * as dom from "react-dom";
import { themeText as t } from "./i18n";
import { PaneAction } from "./content/parts";
import { getNative, SHOWN_EVENT, send, setCvar, useNative } from "./native";
import { Options, Track, Value } from "./ui/settings-controls";
import { cosmicIcon, useCosmicAvatar } from "./ui/cosmic-avatar";
import { Glyph } from "./ui/glyph";
import { LegendStack } from "./ui/legend";
import { DetailVisible } from "./ui/menu-presentation";
import { LOWER, LOWEST, pacer, plan, tier, widest } from "./ui/performance";
import { usePreferences } from "./ui/preferences";
import { sceneClock } from "./ui/scene-clock";
import { toggleTheme, useTheme } from "./ui/theme";
import { useStarDensity, useThemeOption } from "./ui/theme-options";
import { TileNav } from "./ui/tile-nav";
import { showToast } from "./ui/toast";

export {
  DetailVisible, getNative, Glyph, LegendStack, LOWER, LOWEST, Options, pacer, PaneAction, plan,
  sceneClock, send, setCvar, SHOWN_EVENT, t, tier, TileNav, toggleTheme, Track, useNative,
  cosmicIcon, showToast, useCosmicAvatar, usePreferences, useStarDensity, useTheme, useThemeOption, Value, widest
};
export type { BladeDef } from "./ui/blade";
export type { MenuItem } from "./ui/blade-menu";
export type { GlyphName, Glyphs } from "./ui/glyph";
export type { FrameProps, Hub, ThemeModule } from "./ui/theme-module";
export type { ThemeLayer, ThemePack } from "./ui/theme-pack";
export type { Cell } from "./ui/tile-grid";

/** What `import … from` gives a theme (tools/build-theme.mjs). */
export const api = {
  react: React, "react/jsx-runtime": jsx, "react-dom": dom,
  macxenos: {
    DetailVisible, getNative, Glyph, LegendStack, LOWER, LOWEST, Options, pacer, PaneAction, plan,
    sceneClock, send, setCvar, SHOWN_EVENT, t, tier, TileNav, toggleTheme, Track, useNative,
    cosmicIcon, showToast, useCosmicAvatar, usePreferences, useStarDensity, useTheme, useThemeOption, Value, widest
  }
};
