import { StrictMode, useMemo } from "react";
import { createRoot } from "react-dom/client";
import "./globals.css";
import { buildBlades } from "./content/blades";
import { useNative } from "./native";
import { useLanguage } from "./i18n";
import { api } from "./theme-api";
import { BladeDeck } from "./ui/blade-deck";
import { DashboardField } from "./ui/dashboard-field";
import { startGamepad } from "./ui/gamepad";
import { FirstLaunchOffer } from "./ui/first-launch-offer";
import { usePreferences } from "./ui/preferences";
import { useThemeAudio } from "./ui/theme-audio";
import { ThemeBoundary } from "./ui/theme-boundary";
import { provideApi } from "./ui/theme-module";
import { ThemeScene } from "./ui/theme-scene";
import { moduleFor, packFor, packId, themesReady, type ThemePack } from "./ui/theme-pack";

function ThemeSound({ pack }: { pack: ThemePack }) {
  useThemeAudio(pack);
  return null;
}

function Background() {
  const { theme } = usePreferences();
  const pack = packFor(theme);
  if (!pack) return <DashboardField />;
  const day = theme.startsWith("day:");
  const opacity = day ? pack.vignette?.day : pack.vignette?.night;
  const { Scene = ThemeScene, lasting } = moduleFor(theme);
  return <>
    <ThemeSound pack={pack} />
    <Scene key={lasting ? packId(pack) : theme} theme={packId(pack)} pack={pack} day={day} />
    {!!opacity && <div aria-hidden="true" className="theme-vignette" style={{ opacity }} />}
  </>;
}

function App() {
  const state = useNative();
  // The blades' text is read when they are built: build them again when the
  // language changes.
  const language = useLanguage();
  // So does the theme: some have a row of their own.
  const { theme } = usePreferences();
  const blades = useMemo(() => buildBlades(state), [state, language, theme]);
  return <ThemeBoundary theme={theme}>
    <Background />
    {state.connected && <>
      <BladeDeck blades={blades} />
      <FirstLaunchOffer />
    </>}
  </ThemeBoundary>;
}

provideApi(api);
await themesReady;
startGamepad();

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App />
  </StrictMode>
);
