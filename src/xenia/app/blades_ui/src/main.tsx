import { StrictMode, useMemo } from "react";
import { createRoot } from "react-dom/client";
import "./globals.css";
import { buildBlades } from "./content/blades";
import { useNative } from "./native";
import { useLanguage } from "./i18n";
import { BladeDeck } from "./ui/blade-deck";
import { DashboardField } from "./ui/dashboard-field";
import { startGamepad } from "./ui/gamepad";
import { FirstLaunchOffer } from "./ui/first-launch-offer";
import { usePreferences } from "./ui/preferences";
import { ThemeScene } from "./ui/theme-scene";
import { packFor, themesReady } from "./ui/theme-pack";

function Background() {
  const { theme } = usePreferences();
  const pack = packFor(theme);
  if (!pack) return <DashboardField />;
  const day = theme.startsWith("day:");
  const opacity = day ? pack.vignette?.day : pack.vignette?.night;
  return <>
    <ThemeScene key={theme} pack={pack} day={day} />
    {!!opacity && <div aria-hidden="true" className="theme-vignette" style={{ opacity }} />}
  </>;
}

function App() {
  const state = useNative();
  // The blades' text is read when they are built: build them again when the
  // language changes.
  const language = useLanguage();
  const blades = useMemo(() => buildBlades(state), [state, language]);
  if (!state.connected) return <Background />;
  return (
    <>
      <Background />
      <BladeDeck blades={blades} />
      <FirstLaunchOffer />
    </>
  );
}

await themesReady;
startGamepad();

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App />
  </StrictMode>
);
