import { useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import { send, useNative } from "../native";
import { t } from "../i18n";
import { formatTextureBytes } from "./texture-format";

/**
 * Said once, the first time somebody opens High-resolution textures: what is
 * saved there takes a lot of storage, and an external drive suits a Mac with
 * a small one. A or B goes on to the page; the folder can be chosen from here.
 * It counts as seen once answered, not when it appears.
 */
const KEY = "macxenos-texture-storage-notice";

let open = false;
let seen = false;
const listeners = new Set<() => void>();
const set = (value: boolean) => {
  open = value;
  for (const listener of listeners) listener();
};
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};

/** The page was opened (blade-menu.tsx). */
export function noticeTextureStorage() {
  try { seen ||= localStorage.getItem(KEY) === "seen"; } catch { /* This session only. */ }
  if (!seen && !open) set(true);
}

function answer() {
  seen = true;
  try { localStorage.setItem(KEY, "seen"); } catch { /* This session only. */ }
  set(false);
}

export function TextureStorageNotice() {
  return useSyncExternalStore(subscribe, () => open) ? <Notice /> : null;
}

function Notice() {
  const { cvars, textureJob } = useNative();
  const dialog = useRef<HTMLDialogElement>(null);
  const [focus, setFocus] = useState(0);
  const limit = Number(cvars.texture_cache_limit_gb?.value ?? 0);
  const free = textureJob?.freeBytes ?? 0;

  // A dialog of its own is above a theme's windows too, and gives focus back
  // to the page when it closes.
  useLayoutEffect(() => {
    const modal = dialog.current!;
    modal.showModal();
    return () => modal.close();
  }, []);

  useLayoutEffect(() => {
    const buttons = dialog.current!.querySelectorAll("button");
    buttons[focus].focus();
    // Captured before the page sees it. Others (the dashboard key) pass.
    function keydown(event: KeyboardEvent) {
      if (event.metaKey || event.ctrlKey || event.altKey) return;
      const key = event.key.length === 1 ? event.key.toLowerCase() : event.key;
      if (key === "ArrowLeft" || key === "ArrowUp") setFocus(0);
      else if (key === "ArrowRight" || key === "ArrowDown") setFocus(1);
      else if (key === "Tab") setFocus(1 - focus);
      else if (key === "b" || key === "Escape") { if (!event.repeat) answer(); }
      else if (key === "a" || key === "Enter" || key === " ") { if (!event.repeat) buttons[focus].click(); }
      else if (key !== "x" && key !== "y") return;
      event.preventDefault();
      event.stopImmediatePropagation();
    }
    window.addEventListener("keydown", keydown, true);
    return () => window.removeEventListener("keydown", keydown, true);
  }, [focus]);

  const facts = [
    free > 0 && [t("textures.cacheManager.freeOnDisk"), formatTextureBytes(free)],
    [t("textures.limit"), limit ? t("textures.limit.gb", { count: limit }) : t("textures.limit.none")]
  ].filter((fact) => fact !== false);
  const choose = () => {
    answer();
    send({ op: "pickFolder", name: "texture_pack_path", title: t("textures.folder") });
  };

  return (
    <dialog
      ref={dialog}
      id="texture-storage-notice"
      aria-modal="true"
      aria-labelledby="texture-storage-title"
      aria-describedby="texture-storage-text"
      className="offer m-auto w-full max-w-[34em] rounded-[14px] p-[1.4em_1.6em] backdrop:bg-black/55"
      onCancel={(event) => { event.preventDefault(); answer(); }}
    >
      <h2 id="texture-storage-title" className="offer-title m-0">{t("textures.notice.title")}</h2>
      <div id="texture-storage-text" className="my-[0.9em] grid gap-[0.7em]">
        <p className="m-0">{t("textures.notice.detail")}</p>
        <p className="m-0">{t("textures.notice.drive")}</p>
        <dl className="offer-note m-0 grid grid-cols-[auto_1fr] gap-x-[1em] gap-y-[0.2em]">
          {facts.map(([name, value]) => (
            <div key={name} className="contents">
              <dt>{name}</dt>
              <dd className="m-0">{value}</dd>
            </div>
          ))}
        </dl>
      </div>
      <div className="flex flex-wrap gap-[0.75em]">
        {[t("firstLaunch.continue"), t("folder.choose")].map((label, index) => (
          <button
            key={index}
            type="button"
            data-focused={focus === index || undefined}
            className="offer-button inline-flex min-h-[2.5em] flex-1 cursor-pointer items-center justify-center gap-[0.6em] rounded-[8px] px-[1em]"
            onFocus={() => setFocus(index)}
            onMouseEnter={() => setFocus(index)}
            onClick={index ? choose : answer}
          >
            {focus === index ? (
              <span className="pad-key pad-key--a" aria-hidden="true">A</span>
            ) : index === 0 ? (
              <span className="pad-key pad-key--b" aria-hidden="true">B</span>
            ) : null}
            {label}
          </button>
        ))}
      </div>
    </dialog>
  );
}
