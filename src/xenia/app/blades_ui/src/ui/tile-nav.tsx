import type { ReactNode } from "react";
import { t, themeText } from "../i18n";
import { Glyph, type GlyphName } from "./glyph";
import { LegendStack } from "./legend";
import { usePreferences } from "./preferences";
import { toggleTheme, useTheme } from "./theme";
import type { FrameProps } from "./theme-module";
import { useMenuBackground } from "./theme-options";

/** The strip of categories over a theme's scene, with the current one's name
    under it. A theme can draw each category's picture, and a mark by the name. */
export function TileNav({ blades, current, expanded, icons, menu, expand, toggle, before, picture, mark }: FrameProps & {
  before?: ReactNode;
  picture?: (glyph: GlyphName) => ReactNode;
  mark?: (glyph: GlyphName) => ReactNode;
}) {
  const panel = useMenuBackground(usePreferences().theme);
  const shade = useTheme();
  const icon = (id: string) => icons[id] ?? "gear";
  const words = menu?.categories === "labels";
  return <>
    <nav className="tile-nav" data-theme-nav data-categories={menu?.categories} data-expanded={expanded} data-panel={panel.enabled}>
      {!words && before}
      {blades.map((blade, index) => (
        <button key={blade.id} type="button" onClick={() => toggle(index)}
          aria-label={blade.label} aria-expanded={index === current && expanded} aria-controls={blade.id}
          aria-current={index === current ? "page" : undefined} title={blade.title}>
          {!words && (picture ? picture(icon(blade.id)) : <Glyph name={icon(blade.id)} />)}
          <span className={menu?.categories === "icons" ? "sr-only" : undefined}>{blade.label}</span>
        </button>
      ))}
    </nav>
    {!expanded && <div className="tile-caption">
      <h2>{mark?.(icon(blades[current].id))}{blades[current].title}</h2>
      <LegendStack side="left" entries={[
        { button: "a", label: t("legend.select"), onClick: expand },
        { button: "y", label: themeText(shade === "dark" ? "legend.day" : "legend.night"), onClick: toggleTheme }
      ]} />
    </div>}
  </>;
}
