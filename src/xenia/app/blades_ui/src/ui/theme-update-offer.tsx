import { useLayoutEffect, useRef, useState } from "react";
import { t } from "../i18n";
import { keptPack, themeTitle } from "./theme-pack";
import { deferUpdate, shouldPrompt, updateTheme, useThemeUpdates, type Entry } from "./theme-updates";

export function ThemeUpdateOffer() {
  const entry = useThemeUpdates().find(shouldPrompt);
  return entry ? <Prompt key={entry.name + ":" + entry.release} entry={entry} /> : null;
}

function Prompt({ entry }: { entry: Entry }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [focus, setFocus] = useState(0);
  const [busy, setBusy] = useState(false);
  const [failed, setFailed] = useState(false);
  const current = keptPack(entry.name);

  useLayoutEffect(() => {
    const modal = dialog.current!;
    modal.showModal();
    return () => modal.close();
  }, []);

  useLayoutEffect(() => {
    const buttons = dialog.current!.querySelectorAll("button");
    if (!busy) buttons[focus].focus();
    function keydown(event: KeyboardEvent) {
      if (event.metaKey || event.ctrlKey || event.altKey) return;
      event.stopImmediatePropagation();
      event.preventDefault();
      if (busy || event.repeat) return;
      switch (event.key.toLowerCase()) {
        case "arrowleft": case "arrowup": setFocus(0); break;
        case "arrowright": case "arrowdown": setFocus(1); break;
        case "tab": setFocus(1 - focus); break;
        case "b": case "escape": buttons[1].click(); break;
        case "a": case "enter": case " ": buttons[focus].click(); break;
      }
    }
    window.addEventListener("keydown", keydown, true);
    return () => window.removeEventListener("keydown", keydown, true);
  }, [focus, busy]);

  async function download() {
    setBusy(true);
    setFailed(false);
    try { await updateTheme(entry); }
    catch { setFailed(true); }
    finally { setBusy(false); }
  }

  return <dialog ref={dialog} id="theme-update" aria-modal="true" aria-labelledby="theme-update-title"
    aria-describedby={entry.notes ? "theme-release theme-notes" : "theme-release"} className="offer m-auto w-full max-w-[32em] rounded-[14px] p-[1.5em] backdrop:bg-black/55"
    onCancel={event => { event.preventDefault(); if (!busy) deferUpdate(entry); }}>
    <h2 id="theme-update-title" className="offer-title m-0 break-words">{t("themes.detected", {name: themeTitle(entry)})}</h2>
    <p id="theme-release" className="my-[0.8em]">v{current?.release} → <strong>v{entry.release}</strong></p>
    {entry.notes && <p id="theme-notes" className="offer-note my-[0.6em] break-words">{entry.notes}</p>}
    {failed && <p role="alert" className="my-[0.8em]">{t("themes.error")}</p>}
    <div className="flex flex-wrap gap-[0.75em]">
      {[busy ? t("themes.loading") : t("soundOffer.download"), t("themes.later")].map((label, i) =>
        <button key={i} type="button" disabled={busy} data-focused={focus === i || undefined}
          className="offer-button inline-flex min-h-[2.5em] flex-1 cursor-pointer items-center justify-center gap-[0.6em] rounded-[8px] px-[1em]"
          onFocus={() => setFocus(i)} onMouseEnter={() => setFocus(i)}
          onClick={i ? () => deferUpdate(entry) : download}>
          <span aria-hidden="true" className={i ? "pad-key pad-key--b" : "pad-key pad-key--a"}>{i ? "B" : "A"}</span>
          {label}
        </button>)}
    </div>
  </dialog>;
}
