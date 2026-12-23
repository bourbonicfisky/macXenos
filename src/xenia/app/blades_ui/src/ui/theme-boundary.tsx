import { Component, type ReactNode } from "react";
import { setPreference } from "./preferences";
import { packFor } from "./theme-pack";
import { retireModule } from "./theme-module";

/** A theme that fails while drawing gives way to Blades, so that a broken one
    can never keep a player out of the dashboard. */
export class ThemeBoundary extends Component<{ theme: string; children: ReactNode }, { failed: boolean }> {
  state = { failed: false };
  static getDerivedStateFromError() { return { failed: true }; }
  componentDidCatch(error: Error) {
    const pack = packFor(this.props.theme);
    // Not the theme's doing: nothing here can help.
    if (!pack) throw error;
    console.error(`Theme ${pack.name} failed`, error);
    retireModule(pack);
    setPreference("theme", "system");
    this.setState({ failed: false });
  }
  render() { return this.state.failed ? null : this.props.children; }
}
