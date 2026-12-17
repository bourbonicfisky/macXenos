import { useEffect, useRef, useState } from "react";
import { send, useNative } from "../native";
import { t } from "../i18n";

/**
 * First-launch question about macOS Local Network access for System Link.
 * Shown once, after the dashboard-sounds and update-check offers have had
 * their turn: ↑ ↓ pick an option, A chooses it, B/Escape picks "Not now".
 * Choosing "Allow" triggers macOS's native Local Network permission dialog;
 * choosing "Not now" skips touching any LAN socket so single-player users are
 * never interrupted by a surprise OS permission prompt.
 */
export function LocalNetworkOffer() {
  const { connected, dashSounds, updater, localNetwork } = useNative();
  const [answered, setAnswered] = useState(false);
  const [focus, setFocus] = useState(0);
  const buttons = useRef<(HTMLButtonElement | null)[]>([]);

  const soundsPending = !dashSounds.asked && dashSounds.status === "missing";
  const updatePending = updater.available && !updater.asked;
  const open =
    connected &&
    !answered &&
    localNetwork.available &&
    !localNetwork.asked &&
    !soundsPending &&
    !updatePending;

  const options = [
    { allow: true, label: t("localNetworkOffer.allow") },
    { allow: false, label: t("localNetworkOffer.notNow") }
  ];

  const answer = (allow: boolean) => {
    setAnswered(true);
    send({ op: "localNetworkOffer", allow });
  };

  useEffect(() => {
    if (!open) return;
    buttons.current[focus]?.focus();
  });

  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => {
      const key = event.key;
      let handled = true;
      if (key === "ArrowUp" || key === "ArrowLeft") setFocus(Math.max(0, focus - 1));
      else if (key === "ArrowDown" || key === "ArrowRight") {
        setFocus(Math.min(options.length - 1, focus + 1));
      } else if (key === "Enter" || key === " " || key === "a" || key === "A") {
        answer(options[focus].allow);
      } else if (key === "b" || key === "B" || key === "Escape") answer(false);
      else if (key === "Tab") setFocus((focus + 1) % options.length);
      else if (key === "x" || key === "y" || key === "X" || key === "Y") {
        // Nothing here, and not for the blades underneath either.
      } else handled = false;
      if (handled) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    };
    window.addEventListener("keydown", onKey, { capture: true });
    return () => window.removeEventListener("keydown", onKey, { capture: true });
  });

  if (!open) return null;
  return (
    <div className="offer-backdrop fixed inset-0 z-50 grid place-items-center p-4">
      <div
        role="alertdialog"
        aria-modal="true"
        aria-labelledby="local-network-offer-title"
        aria-describedby="local-network-offer-text"
        className="offer grid w-full max-w-[34em] gap-[0.8em] rounded-[14px] p-[1.4em_1.6em]"
      >
        <h2 id="local-network-offer-title" className="offer-title m-0">
          {t("localNetworkOffer.title")}
        </h2>
        <div id="local-network-offer-text" className="grid gap-[0.6em]">
          <p className="m-0">{t("localNetworkOffer.detail")}</p>
          <p className="offer-note m-0">{t("localNetworkOffer.later")}</p>
        </div>
        <div className="mt-[0.4em] grid gap-[0.5em]">
          {options.map((option, index) => (
            <button
              key={option.allow ? "allow" : "later"}
              ref={(element) => {
                buttons.current[index] = element;
              }}
              type="button"
              className="offer-button inline-flex min-h-[2.4em] cursor-pointer items-center gap-[0.5em] rounded-[8px] px-[1em]"
              data-focused={focus === index || undefined}
              onMouseEnter={() => setFocus(index)}
              onClick={() => answer(option.allow)}
            >
              {focus === index ? (
                <span className="pad-key pad-key--a" aria-hidden="true">
                  A
                </span>
              ) : !option.allow ? (
                <span className="pad-key pad-key--b" aria-hidden="true">
                  B
                </span>
              ) : null}
              {option.label}
            </button>
          ))}
        </div>
      </div>
    </div>
  );
}
