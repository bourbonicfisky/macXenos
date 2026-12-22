import { createContext, useContext } from "react";
import type { MenuItem } from "./blade-menu";
import type { ThemeMenu } from "./theme-pack";
import { Glyph } from "./glyph";

export const DetailVisible = createContext(false);
export const MenuPresentation = createContext<ThemeMenu | undefined>(undefined);

// The interactive element stays in BladeMenu. Switching presentation must
// never replace its handlers, reorder entries or hide the current value.
export function MenuRowContent({ item, opens }: { item: MenuItem; opens: boolean }) {
  const list = useContext(MenuPresentation)?.list;
  const label = <span className="min-w-0">{item.label}</span>;
  const value = item.value ? (
    <span className={list === "stacked" ? "menu-value text-[0.8em]" :
      "menu-value ml-auto shrink-0 pl-3 text-[0.8em]"}>{item.value}</span>
  ) : null;
  return <>
    {list !== "text" && (item.image
      ? <img className="glyph glyph-image" src={item.image} alt="" aria-hidden="true" />
      : <Glyph name={item.glyph} />)}
    {list === "stacked"
      ? <span className="grid min-w-0">{label}{value}</span>
      : <>{label}{value}</>}
    {opens && <span className={`menu-chevron shrink-0 ${value && list !== "stacked" ? "ml-2" : "ml-auto"}`}
      aria-hidden="true" />}
  </>;
}
