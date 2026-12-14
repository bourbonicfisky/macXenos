import { useEffect, useMemo, useState } from "react";
import { send, useNative, type InstalledContentItem } from "../native";
import { closeSubBlade, openSubBlade, SubBlade } from "./sub-blade";
import { playSound } from "./sound";
import { showToast } from "./toast";
import { t, type MessageKey } from "../i18n";

/**
 * Installed Content: every DLC package (00000002) and Title Update (000B0000)
 * under content_root, on a brushed-metal sub-blade from the right, laid out
 * like Game Folders: a grouped list on the left and a detail card on the right
 * for the highlighted package.
 *
 * Row 0 opens the package installer; every other row is an installed package.
 * X reveals the package in Finder, Y cycles the filter (All / DLC / Title
 * updates), A deletes on a second press (5 s arming timeout), and B goes back.
 */

export const openInstalledContent = () => openSubBlade("installed-content");

const FILTERS = ["all", "dlc", "update"] as const;
type Filter = (typeof FILTERS)[number];
const FILTER_LABEL: Record<Filter, MessageKey> = {
  all: "installedContent.filter.all",
  dlc: "installedContent.filter.dlc",
  update: "installedContent.filter.update"
};

function itemKey(item: InstalledContentItem): string {
  return `${item.xuid}/${item.titleId}/${item.contentType}/${item.fileName}`;
}

function formatSize(bytes: number): string {
  if (bytes >= 1_000_000_000) {
    return t("installedContent.size.gb", { size: (bytes / 1_000_000_000).toFixed(1) });
  }
  if (bytes >= 1_000_000) {
    return t("installedContent.size.mb", { size: Math.round(bytes / 1_000_000) });
  }
  if (bytes >= 1_000) {
    return t("installedContent.size.kb", { size: Math.max(1, Math.round(bytes / 1_000)) });
  }
  return t("installedContent.size.small");
}

function gameHeading(item: InstalledContentItem): string {
  return item.titleName || item.titleId;
}

export function InstalledContent() {
  const { installedContent } = useNative();
  const [filter, setFilter] = useState<Filter>("all");
  const [armed, setArmed] = useState<string | null>(null);

  useEffect(() => {
    if (!armed) return;
    const timer = window.setTimeout(() => setArmed(null), 5000);
    return () => window.clearTimeout(timer);
  }, [armed]);

  const items = useMemo(() => {
    const filtered =
      filter === "all"
        ? installedContent
        : installedContent.filter((item) => item.kind === filter);
    return [...filtered].sort(
      (a, b) =>
        gameHeading(a).localeCompare(gameHeading(b), undefined, { numeric: true, sensitivity: "base" }) ||
        a.titleId.localeCompare(b.titleId) ||
        (a.kind === b.kind ? 0 : a.kind === "dlc" ? -1 : 1) ||
        a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: "base" })
    );
  }, [installedContent, filter]);

  const groups = useMemo(() => {
    const out: { titleId: string; heading: string; startIndex: number; items: InstalledContentItem[] }[] = [];
    let index = 0;
    for (const item of items) {
      const last = out[out.length - 1];
      if (last && last.titleId === item.titleId) {
        last.items.push(item);
      } else {
        out.push({ titleId: item.titleId, heading: gameHeading(item), startIndex: index, items: [item] });
      }
      index++;
    }
    return out;
  }, [items]);

  const dlcTotal = installedContent.filter((item) => item.kind === "dlc").length;
  const updateTotal = installedContent.filter((item) => item.kind === "update").length;
  const totalBytes = installedContent.reduce((sum, item) => sum + item.bytes, 0);

  const cycleFilter = () => {
    if (!installedContent.length) return;
    const next = FILTERS[(FILTERS.indexOf(filter) + 1) % FILTERS.length];
    setFilter(next);
    setArmed(null);
    playSound("toggle");
    showToast(t("installedContent.title"), t(FILTER_LABEL[next]), { sound: false });
  };

  const reveal = (item: InstalledContentItem | undefined) => {
    if (!item) return;
    send({
      op: "installedContentReveal",
      xuid: item.xuid,
      titleId: item.titleId,
      contentType: item.contentType,
      fileName: item.fileName
    });
  };

  const activate = (index: number) => {
    if (index === 0) {
      setArmed(null);
      closeSubBlade();
      send({ op: "installContent" });
      return;
    }
    const item = items[index - 1];
    if (!item) return;
    const key = itemKey(item);
    if (armed !== key) {
      setArmed(key);
      return;
    }
    setArmed(null);
    send({
      op: "installedContentDelete",
      xuid: item.xuid,
      titleId: item.titleId,
      contentType: item.contentType,
      fileName: item.fileName
    });
    showToast(t("installedContent.deleted"), item.name);
  };

  const [focusedIndex, setFocusedIndex] = useState(0);
  const focusedItem = focusedIndex > 0 ? items[focusedIndex - 1] : undefined;

  return (
    <SubBlade
      id="installed-content"
      side="right"
      tone="metal"
      title={t("installedContent.title")}
      count={items.length + 1}
      resetKey={filter}
      onActivate={activate}
      onX={focusedItem ? () => reveal(focusedItem) : undefined}
      onY={installedContent.length ? cycleFilter : undefined}
      onFocusChange={(index) => {
        setFocusedIndex(index);
        const item = index > 0 ? items[index - 1] : undefined;
        if (armed && (!item || itemKey(item) !== armed)) setArmed(null);
      }}
      legend={(focus) => {
        const item = focus > 0 ? items[focus - 1] : undefined;
        const isArmed = item ? armed === itemKey(item) : false;
        return {
          left: [
            ...(installedContent.length
              ? [{ button: "y" as const, label: t("installedContent.filter", { kind: t(FILTER_LABEL[filter]) }), onClick: cycleFilter }]
              : []),
            ...(item
              ? [{ button: "x" as const, label: t("installedContent.reveal"), onClick: () => reveal(item) }]
              : [])
          ],
          right: [
            { button: "b", label: t("legend.back") },
            {
              button: "a",
              label:
                focus === 0
                  ? t("installedContent.installShort")
                  : isArmed
                    ? t("legend.confirm")
                    : t("installedContent.deleteShort")
            }
          ]
        };
      }}
    >
      {(rowProps, focus) => {
        const item = focus > 0 ? items[focus - 1] : undefined;
        const isArmed = item ? armed === itemKey(item) : false;
        return (
          <div className="grid grid-cols-1 items-start gap-x-[clamp(16px,2.6%,40px)] gap-y-[1em] min-[860px]:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]">
            <ul className="subblade-list subblade-menu m-0 grid list-none p-0" aria-label={t("installedContent.title")}>
              <li className="subblade-item">
                <button type="button" {...rowProps(0)}>
                  <span className="subblade-label truncate">{t("installedContent.install")}</span>
                </button>
              </li>
              {groups.map((group) => (
                <li key={group.titleId} className="contents">
                  <div className="menu-section subblade-section" aria-hidden="true">
                    {group.heading}
                  </div>
                  {group.items.map((entry, offset) => {
                    const rowIndex = group.startIndex + offset + 1;
                    const key = itemKey(entry);
                    const entryArmed = armed === key;
                    return (
                      <div key={key} className="subblade-item">
                        <button type="button" {...rowProps(rowIndex)}>
                          <span className="grid min-w-0">
                            <span className="subblade-label truncate">{entry.name}</span>
                            <span className="subblade-sub truncate">
                              {t(entry.kind === "dlc" ? "installedContent.kind.dlc" : "installedContent.kind.update")}
                              {" · "}
                              {formatSize(entry.bytes)}
                            </span>
                          </span>
                          {entryArmed ? (
                            <span className="subblade-action ml-auto text-[0.7em]" data-armed>
                              {t("installedContent.deletePrompt")}
                            </span>
                          ) : (
                            <span className="content-kind-tag ml-auto" data-kind={entry.kind}>
                              {t(entry.kind === "dlc" ? "installedContent.badge.dlc" : "installedContent.badge.update")}
                            </span>
                          )}
                        </button>
                      </div>
                    );
                  })}
                </li>
              ))}
            </ul>

            <div className="grid gap-[0.7em] text-[0.82em]">
              {item ? (
                <>
                  <section className="subblade-card">
                    <div className="subblade-card-head flex items-center gap-[0.6em]">
                      {item.icon ? (
                        <img className="installed-content-icon" src={item.icon} alt="" aria-hidden="true" />
                      ) : null}
                      <h3 className="m-0 min-w-0 truncate text-[1em]">{item.name}</h3>
                    </div>
                    <dl className="subblade-card-body m-0 grid grid-cols-[auto_1fr] gap-x-[1em] gap-y-[0.25em]">
                      <dt>{t("installedContent.field.game")}</dt>
                      <dd className="m-0 truncate text-right">{gameHeading(item)}</dd>
                      <dt>{t("installedContent.field.titleId")}</dt>
                      <dd className="m-0 text-right font-mono">{item.titleId}</dd>
                      <dt>{t("installedContent.field.type")}</dt>
                      <dd className="m-0 text-right">
                        {t(item.kind === "dlc" ? "installedContent.kind.dlc" : "installedContent.kind.update")}
                      </dd>
                      <dt>{t("installedContent.field.size")}</dt>
                      <dd className="m-0 text-right">{formatSize(item.bytes)}</dd>
                    </dl>
                  </section>
                  <section className="subblade-card">
                    <p className="subblade-card-body m-0 [overflow-wrap:anywhere]">{item.path}</p>
                  </section>
                  <section className="subblade-card subblade-card--tall">
                    <p className="subblade-card-body m-0">
                      {isArmed
                        ? t("installedContent.armed", { size: formatSize(item.bytes) })
                        : t("installedContent.deleteHint")}
                    </p>
                  </section>
                </>
              ) : (
                <>
                  <section className="subblade-card">
                    <h3 className="subblade-card-head m-0">{t("installedContent.install")}</h3>
                    <p className="subblade-card-body m-0">{t("home.install.detail")}</p>
                  </section>
                  <section className="subblade-card subblade-card--tall">
                    <p className="subblade-card-body m-0">
                      {installedContent.length
                        ? items.length
                          ? t("installedContent.summary", {
                              dlc: dlcTotal,
                              updates: updateTotal,
                              size: formatSize(totalBytes)
                            })
                          : t("installedContent.filterEmpty", { kind: t(FILTER_LABEL[filter]) })
                        : t("installedContent.empty")}
                    </p>
                  </section>
                </>
              )}
            </div>
          </div>
        );
      }}
    </SubBlade>
  );
}
