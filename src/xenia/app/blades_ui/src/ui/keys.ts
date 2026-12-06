/**
 * Whether a keypress is a plain shortcut for the dashboard: no Command,
 * Control or Option held (those belong to the browser and the OS), and not
 * typed into a text field. Checkboxes and radios are part of the dashboard's
 * own menus, so the d-pad keeps working on them. Single-line text inputs still
 * let ↑ ↓ (and controller B / Escape) leave the field so a controller never
 * gets trapped inside an input.
 */
export function isDashboardKey(event: KeyboardEvent): boolean {
  if (event.metaKey || event.ctrlKey || event.altKey) return false;
  const target = event.target as HTMLElement | null;
  const textInput = target?.closest(
    'input:not([type="checkbox"]):not([type="radio"]), textarea, select'
  );
  if (!textInput) return true;
  if (textInput.tagName === "INPUT") {
    if (event.key === "ArrowUp" || event.key === "ArrowDown") return true;
    // Gamepad presses are dispatched synthetically (isTrusted === false), so
    // controller B / Escape can always back out without hijacking keyboard "b".
    if (!event.isTrusted && (event.key === "b" || event.key === "B" || event.key === "Escape")) {
      return true;
    }
  }
  return false;
}
