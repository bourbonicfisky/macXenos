import { usePreferences } from "./preferences";
import { moduleFor, packFor } from "./theme-pack";
import { ThemeUpdateOffer } from "./theme-update-offer";
import { useEffect, useRef, useState } from "react";
import { send, useNative, type DashSounds } from "../native";
import { downloadDashSounds, packCredit } from "./sound-offer";
import { showToast } from "./toast";
import { updateSchedule } from "./update-offer";
import { t } from "../i18n";

/**
 * Unified first-launch setup modal over the blades. Combines all pending
 * one-time setup questions into a single console-style dialog:
 *   - Software updates (defaults to "launch", marked Recommended)
 *   - Local network access for System Link (defaults to Allow)
 *   - Dashboard sounds pack download (defaults to Download / Yes)
 *
 * Only unanswered, available items appear, so existing users who already
 * answered earlier prompts only see what is new.
 *
 * Navigation:
 *   ↑ / ↓        move between preference rows and Continue
 *   ← / →        change the focused row's selection
 *   A / Enter    on Continue: save and apply all choices; on a row: cycle choice
 *   B / Escape   skip with off/not-now defaults for pending items
 */

type Schedule = "launch" | "weekly" | "monthly" | "never";
type RowId = "update" | "localNetwork" | "sounds" | "continue";

/** Toasts once a dashboard-sounds download finishes, wherever it was started. */
function useDownloadNotice(status: DashSounds["status"], error: string) {
  const last = useRef(status);
  useEffect(() => {
    const was = last.current;
    last.current = status;
    if (was !== "downloading") return;
    if (status === "ready") showToast(t("soundOffer.title"), t("soundOffer.ready"));
    else if (status === "failed") {
      showToast(t("soundOffer.failed"), error || t("soundOffer.failedHint"), { sound: false });
    }
  }, [status, error]);
}

export function FirstLaunchOffer() {
  const { connected, dashSounds, updater, localNetwork } = useNative();
  const { theme } = usePreferences();
  const [answered, setAnswered] = useState(false);

  // Recommended / user-friendly defaults: check at launch, allow System Link,
  // and download the dashboard sound pack.
  const [schedule, setSchedule] = useState<Schedule>("launch");
  const [allowLocalNetwork, setAllowLocalNetwork] = useState(true);
  const [downloadSounds, setDownloadSounds] = useState(true);

  useDownloadNotice(dashSounds.status, dashSounds.error);

  const needUpdate = updater.available && !updater.asked;
  const needLocalNetwork = localNetwork.available && !localNetwork.asked;
  const needSounds = !dashSounds.asked && dashSounds.status === "missing";

  const rows: RowId[] = [];
  if (needUpdate) rows.push("update");
  if (needLocalNetwork) rows.push("localNetwork");
  if (needSounds) rows.push("sounds");
  rows.push("continue");

  const open = connected && !answered && rows.length > 1;
  const singleSection = rows.length === 2 ? rows[0] : null;

  // Start focus on Continue so accepting the recommended defaults takes one press.
  const [focusRow, setFocusRow] = useState<RowId>("continue");
  const effectiveFocus: RowId = rows.includes(focusRow) ? focusRow : "continue";
  const focusIndex = rows.indexOf(effectiveFocus);

  const rowRefs = useRef<Partial<Record<RowId, HTMLElement | null>>>({});
  const updateOptions = updateSchedule();
  const networkOptions = [
    { value: true, label: t("localNetworkOffer.allow") },
    { value: false, label: t("localNetworkOffer.notNow") }
  ];
  const soundOptions = [
    { value: true, label: t("soundOffer.download") },
    { value: false, label: t("soundOffer.decline") }
  ];

  const commit = (chosen: { schedule: Schedule; allowLocalNetwork: boolean; downloadSounds: boolean }) => {
    setAnswered(true);
    if (needSounds) {
      if (chosen.downloadSounds) downloadDashSounds();
      else send({ op: "dashSounds", action: "decline" });
    }
    if (needUpdate) {
      send({ op: "updateOffer", schedule: chosen.schedule });
    }
    if (needLocalNetwork) {
      send({ op: "localNetworkOffer", allow: chosen.allowLocalNetwork });
    }
  };

  const stepOption = (row: RowId, delta: number) => {
    if (row === "update") {
      const idx = updateOptions.findIndex((o) => o.value === schedule);
      const next = (idx + delta + updateOptions.length) % updateOptions.length;
      setSchedule(updateOptions[next].value as Schedule);
    } else if (row === "localNetwork") {
      setAllowLocalNetwork((v) => !v);
    } else if (row === "sounds") {
      setDownloadSounds((v) => !v);
    }
  };

  useEffect(() => {
    if (!open) return;
    rowRefs.current[effectiveFocus]?.focus();
  });

  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => {
      const key = event.key;
      let handled = true;
      if (key === "ArrowUp") {
        setFocusRow(rows[Math.max(0, focusIndex - 1)]);
      } else if (key === "ArrowDown") {
        setFocusRow(rows[Math.min(rows.length - 1, focusIndex + 1)]);
      } else if (key === "Tab") {
        const delta = event.shiftKey ? -1 : 1;
        setFocusRow(rows[(focusIndex + delta + rows.length) % rows.length]);
      } else if (key === "ArrowLeft") {
        stepOption(effectiveFocus, -1);
      } else if (key === "ArrowRight") {
        stepOption(effectiveFocus, 1);
      } else if (key === "Enter" || key === " " || key === "a" || key === "A") {
        if (effectiveFocus === "continue") {
          commit({ schedule, allowLocalNetwork, downloadSounds });
        } else {
          stepOption(effectiveFocus, 1);
        }
      } else if (key === "b" || key === "B" || key === "Escape") {
        commit({ schedule: "never", allowLocalNetwork: false, downloadSounds: false });
      } else if (key === "x" || key === "y" || key === "X" || key === "Y") {
        // Consume other face buttons while the modal is up.
      } else {
        handled = false;
      }
      if (handled) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    };
    window.addEventListener("keydown", onKey, { capture: true });
    return () => window.removeEventListener("keydown", onKey, { capture: true });
  });

  if (!open) {
    const { Prompt } = moduleFor(theme);
    return Prompt ? <Prompt theme={theme} name={packFor(theme)!.name}><ThemeUpdateOffer /></Prompt> : <ThemeUpdateOffer />;
  }

  const heading =
    singleSection === "update"
      ? t("updateOffer.title")
      : singleSection === "localNetwork"
        ? t("localNetworkOffer.title")
        : singleSection === "sounds"
          ? t("soundOffer.title")
          : t("firstLaunch.title");

  const subtitle =
    singleSection === "update"
      ? t("updateOffer.later")
      : singleSection === "localNetwork"
        ? t("localNetworkOffer.later")
        : singleSection === "sounds"
          ? t("soundOffer.later")
          : t("firstLaunch.subtitle");

  return (
    <div className="offer-backdrop fixed inset-0 z-50 grid place-items-center p-4">
      <div
        role="alertdialog"
        aria-modal="true"
        aria-labelledby="first-launch-title"
        aria-describedby="first-launch-subtitle"
        className="offer offer--setup grid max-h-[92dvh] w-full max-w-[42em] gap-[0.85em] overflow-y-auto rounded-[14px] p-[1.35em_1.6em]"
      >
        <div className="grid gap-[0.25em]">
          <h2 id="first-launch-title" className="offer-title m-0">
            {heading}
          </h2>
          <p id="first-launch-subtitle" className="offer-note m-0">
            {subtitle}
          </p>
        </div>

        <div className="grid gap-[0.65em]">
          {needUpdate ? (
            <div
              ref={(el) => {
                rowRefs.current.update = el;
              }}
              tabIndex={-1}
              className="offer-section grid gap-[0.45em] rounded-[10px] p-[0.75em_0.95em]"
              data-focused={effectiveFocus === "update" || undefined}
              onMouseEnter={() => setFocusRow("update")}
            >
              {singleSection !== "update" ? (
                <h3 className="offer-section-title m-0">{t("updateOffer.title")}</h3>
              ) : null}
              <p className="offer-section-detail m-0">{t("updateOffer.detail")}</p>
              <div className="mt-[0.15em] flex flex-wrap gap-[0.45em]" role="radiogroup" aria-label={t("updateOffer.title")}>
                {updateOptions.map((option) => {
                  const selected = schedule === option.value;
                  return (
                    <button
                      key={String(option.value)}
                      type="button"
                      role="radio"
                      aria-checked={selected}
                      tabIndex={-1}
                      className="offer-choice inline-flex min-h-[2.15em] cursor-pointer items-center gap-[0.4em] rounded-[8px] px-[0.8em]"
                      data-selected={selected || undefined}
                      onClick={() => {
                        setFocusRow("update");
                        setSchedule(option.value as Schedule);
                      }}
                    >
                      <span>{option.label}</span>
                      {option.recommended ? (
                        <span className="offer-tag">{t("settings.recommended")}</span>
                      ) : null}
                    </button>
                  );
                })}
              </div>
            </div>
          ) : null}

          {needLocalNetwork ? (
            <div
              ref={(el) => {
                rowRefs.current.localNetwork = el;
              }}
              tabIndex={-1}
              className="offer-section grid gap-[0.45em] rounded-[10px] p-[0.75em_0.95em]"
              data-focused={effectiveFocus === "localNetwork" || undefined}
              onMouseEnter={() => setFocusRow("localNetwork")}
            >
              {singleSection !== "localNetwork" ? (
                <h3 className="offer-section-title m-0">{t("localNetworkOffer.title")}</h3>
              ) : null}
              <p className="offer-section-detail m-0">{t("localNetworkOffer.detail")}</p>
              {singleSection !== "localNetwork" ? (
                <p className="offer-note m-0">{t("localNetworkOffer.later")}</p>
              ) : null}
              <div
                className="mt-[0.15em] flex flex-wrap gap-[0.45em]"
                role="radiogroup"
                aria-label={t("localNetworkOffer.title")}
              >
                {networkOptions.map((option) => {
                  const selected = allowLocalNetwork === option.value;
                  return (
                    <button
                      key={option.value ? "allow" : "later"}
                      type="button"
                      role="radio"
                      aria-checked={selected}
                      tabIndex={-1}
                      className="offer-choice inline-flex min-h-[2.15em] cursor-pointer items-center gap-[0.4em] rounded-[8px] px-[0.85em]"
                      data-selected={selected || undefined}
                      onClick={() => {
                        setFocusRow("localNetwork");
                        setAllowLocalNetwork(option.value);
                      }}
                    >
                      <span>{option.label}</span>
                    </button>
                  );
                })}
              </div>
            </div>
          ) : null}

          {needSounds ? (
            <div
              ref={(el) => {
                rowRefs.current.sounds = el;
              }}
              tabIndex={-1}
              className="offer-section grid gap-[0.45em] rounded-[10px] p-[0.75em_0.95em]"
              data-focused={effectiveFocus === "sounds" || undefined}
              onMouseEnter={() => setFocusRow("sounds")}
            >
              {singleSection !== "sounds" ? (
                <h3 className="offer-section-title m-0">{t("soundOffer.title")}</h3>
              ) : null}
              <p className="offer-section-detail m-0">
                {t("soundOffer.detail", { credit: packCredit(dashSounds) })}
              </p>
              <div className="mt-[0.15em] flex flex-wrap gap-[0.45em]" role="radiogroup" aria-label={t("soundOffer.title")}>
                {soundOptions.map((option) => {
                  const selected = downloadSounds === option.value;
                  return (
                    <button
                      key={option.value ? "download" : "decline"}
                      type="button"
                      role="radio"
                      aria-checked={selected}
                      tabIndex={-1}
                      className="offer-choice inline-flex min-h-[2.15em] cursor-pointer items-center gap-[0.4em] rounded-[8px] px-[0.85em]"
                      data-selected={selected || undefined}
                      onClick={() => {
                        setFocusRow("sounds");
                        setDownloadSounds(option.value);
                      }}
                    >
                      <span>{option.label}</span>
                    </button>
                  );
                })}
              </div>
            </div>
          ) : null}
        </div>

        <div className="mt-[0.2em] flex flex-wrap items-center justify-end gap-[0.75em]">
          <button
            ref={(el) => {
              rowRefs.current.continue = el;
            }}
            type="button"
            className="offer-button inline-flex min-h-[2.4em] cursor-pointer items-center gap-[0.5em] rounded-[8px] px-[1.2em]"
            data-focused={effectiveFocus === "continue" || undefined}
            onMouseEnter={() => setFocusRow("continue")}
            onClick={() => commit({ schedule, allowLocalNetwork, downloadSounds })}
          >
            <span className="pad-key pad-key--a" aria-hidden="true">
              A
            </span>
            {t("firstLaunch.continue")}
          </button>
        </div>
      </div>
    </div>
  );
}
