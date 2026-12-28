import { Fragment, useEffect, useMemo, useState } from "react";
import { send, useNative, type TextureCacheEntry } from "../native";
import { openSubBlade, SubBlade } from "./sub-blade";
import { playSound } from "./sound";
import { showToast } from "./toast";
import { formatTextureBytes, textureFilterLabel } from "./texture-format";
import { setKey as entryKey, sortSets, whyUnneeded } from "./texture-sets";
import { formatDate, t } from "../i18n";

/**
 * Manage upscaled textures: a brushed-metal slide-out sub-blade from the right
 * that lists saved 2× textures by game and upscaler, the largest games first.
 * The first row picks everything no longer needed; X deletes what is picked
 * (pressed twice), or with nothing picked keeps the highlighted set out of
 * the storage limit's reach. Saves, games and imported packs aren't here.
 */

export const openTextureCacheManager = () => openSubBlade("texture-cache");

export function TextureCacheManager() {
  const { textureJob, allGames, titleOpen, titleId, cvars } = useNative();
  const running = Boolean(textureJob?.running);

  const entries = useMemo(() => sortSets(textureJob?.cacheEntries ?? []), [textureJob?.cacheEntries]);
  const currentSet = textureJob?.currentSet ?? "";
  const reasons = new Map(
    entries.map((entry) => [
      entryKey(entry),
      whyUnneeded(entry, currentSet, allGames, titleOpen ? titleId : "")
    ])
  );
  const unneeded = entries.filter((entry) => reasons.get(entryKey(entry)));
  const unneededBytes = unneeded.reduce((sum, entry) => sum + entry.bytes, 0);
  // The row above the sets, when there is anything for it to pick.
  const first = unneeded.length ? 1 : 0;
  const limitGb = Number(cvars.texture_cache_limit_gb?.value ?? 0);
  const freeBytes = textureJob?.freeBytes ?? 0;

  const [selected, setSelected] = useState<Set<string>>(() => new Set());
  const [focusedRow, setFocusedRow] = useState(0);
  // X was pressed once: the next press deletes.
  const [confirming, setConfirming] = useState(false);
  useEffect(() => setConfirming(false), [selected, focusedRow]);

  // Drop stale selections whenever cached entries change (e.g. after deletion).
  useEffect(() => {
    const valid = new Set(entries.map(entryKey));
    setSelected((prev) => {
      let changed = false;
      const next = new Set<string>();
      for (const key of prev) {
        if (valid.has(key)) next.add(key);
        else changed = true;
      }
      return changed ? next : prev;
    });
  }, [entries]);

  const totalBytes = entries.reduce((sum, entry) => sum + entry.bytes, 0);
  const selectedEntries = entries.filter((entry) => selected.has(entryKey(entry)));
  const selectedBytes = selectedEntries.reduce((sum, entry) => sum + entry.bytes, 0);
  const allSelected = entries.length > 0 && selectedEntries.length === entries.length;

  const allUnneededSelected = unneeded.every((entry) => selected.has(entryKey(entry)));
  const toggleUnneeded = () => {
    setSelected(allUnneededSelected ? new Set() : new Set(unneeded.map(entryKey)));
    playSound("toggle");
  };

  const toggleIndex = (index: number) => {
    if (index < first) return toggleUnneeded();
    const entry = entries[index - first];
    if (!entry) return;
    const key = entryKey(entry);
    setSelected((prev) => {
      const next = new Set(prev);
      if (next.has(key)) next.delete(key);
      else next.add(key);
      return next;
    });
    playSound("toggle");
  };

  const toggleAll = () => {
    if (!entries.length) return;
    if (allSelected) {
      setSelected(new Set());
    } else {
      setSelected(new Set(entries.map(entryKey)));
    }
    playSound("toggle");
  };

  const deleteSelected = () => {
    if (running || selectedEntries.length === 0) {
      playSound("bump");
      return;
    }
    if (!confirming) {
      setConfirming(true);
      playSound("toggle");
      return;
    }
    const payload = selectedEntries.map((entry) => ({
      titleFolder: entry.titleFolder,
      filter: entry.filter
    }));
    const count = selectedEntries.length;
    const size = formatTextureBytes(selectedBytes);
    setSelected(new Set());
    send({ op: "textureDeleteCacheEntries", entries: payload });
    showToast(
      t("textures.cacheManager.deletedTitle"),
      t("textures.cacheManager.deletedDetail", { count, size })
    );
  };

  const toggleKeep = (entry: TextureCacheEntry | undefined) => {
    if (!entry?.generated) {
      playSound("bump");
      return;
    }
    send({ op: "textureKeep", titleFolder: entry.titleFolder, filter: entry.filter, keep: !entry.keep });
    playSound("toggle");
  };
  const keepLabel = (entry: TextureCacheEntry) =>
    entry.keep ? t("textures.cacheManager.dontKeep") : t("textures.cacheManager.keep");
  const deleteLabel = t(
    confirming ? "textures.cacheManager.confirmDelete" : "textures.cacheManager.deleteSelected",
    { size: formatTextureBytes(selectedBytes) }
  );

  return (
    <SubBlade
      id="texture-cache"
      side="right"
      tone="metal"
      title={t("textures.cacheManager.title")}
      count={entries.length + first}
      onActivate={toggleIndex}
      onX={() =>
        selectedEntries.length ? deleteSelected() : toggleKeep(entries[focusedRow - first])
      }
      onFocusChange={setFocusedRow}
      onY={toggleAll}
      legend={(focus) => {
        const focused = entries[focus - first];
        const focusedChecked =
          focus < first ? allUnneededSelected : focused ? selected.has(entryKey(focused)) : false;
        return {
          left: [
            ...(entries.length
              ? [
                  {
                    button: "y" as const,
                    label: allSelected
                      ? t("textures.cacheManager.clearSelection")
                      : t("textures.cacheManager.selectAll"),
                    onClick: toggleAll
                  }
                ]
              : []),
            ...(selectedEntries.length > 0 && !running
              ? [
                  {
                    button: "x" as const,
                    label: deleteLabel,
                    onClick: deleteSelected
                  }
                ]
              : focused?.generated
                ? [
                    {
                      button: "x" as const,
                      label: keepLabel(focused),
                      onClick: () => toggleKeep(focused)
                    }
                  ]
                : [])
          ],
          right: [
            { button: "b", label: t("legend.back") },
            ...(entries.length
              ? [
                  {
                    button: "a" as const,
                    label: focusedChecked
                      ? t("textures.cacheManager.uncheck")
                      : t("textures.cacheManager.check")
                  }
                ]
              : [])
          ]
        };
      }}
      empty={t("textures.cacheManager.empty")}
    >
      {(rowProps, focus) => {
        if (!entries.length) return null;
        const focused = entries[focus - first];
        return (
          <div className="grid grid-cols-1 items-start gap-x-[clamp(16px,2.6%,40px)] gap-y-[1em] min-[860px]:grid-cols-[minmax(0,1.15fr)_minmax(0,0.85fr)]">
            <ul
              className="subblade-list subblade-menu m-0 grid list-none p-0"
              aria-label={t("textures.cacheManager.title")}
            >
              {first ? (
                <li className="subblade-item">
                  <button
                    type="button"
                    role="checkbox"
                    aria-checked={allUnneededSelected}
                    {...rowProps(0)}
                    className={`${rowProps(0).className} texture-cache-row`}
                  >
                    <span
                      className="texture-cache-box"
                      data-checked={allUnneededSelected || undefined}
                      aria-hidden="true"
                    >
                      {allUnneededSelected ? "✓" : ""}
                    </span>
                    <span className="grid min-w-0">
                      <span className="subblade-label truncate">
                        {t("textures.cacheManager.selectUnneeded")}
                      </span>
                      <span className="subblade-sub">{t("textures.cacheManager.unneededHint")}</span>
                    </span>
                    <span className="texture-cache-size ml-auto shrink-0">
                      {formatTextureBytes(unneededBytes)}
                    </span>
                  </button>
                </li>
              ) : null}
              {entries.map((entry, position) => {
                const index = position + first;
                const prev = position > 0 ? entries[position - 1] : undefined;
                const reason = reasons.get(entryKey(entry));
                const showGroup = !prev || prev.titleFolder !== entry.titleFolder;
                const checked = selected.has(entryKey(entry));
                const gameLabel = entry.titleName || entry.titleFolder;
                const groupHeading =
                  entry.titleId && entry.titleName && entry.titleName !== entry.titleId
                    ? `${entry.titleName} (${entry.titleId})`
                    : gameLabel;
                return (
                  <Fragment key={entryKey(entry)}>
                    {showGroup ? (
                      <li className="menu-section subblade-section" aria-hidden="true">
                        {groupHeading}
                      </li>
                    ) : null}
                    <li className="subblade-item">
                      <button
                        type="button"
                        role="checkbox"
                        aria-checked={checked}
                        {...rowProps(index)}
                        className={`${rowProps(index).className} texture-cache-row`}
                      >
                        <span
                          className="texture-cache-box"
                          data-checked={checked || undefined}
                          aria-hidden="true"
                        >
                          {checked ? "✓" : ""}
                        </span>
                        <span className="grid min-w-0">
                          <span className="subblade-label truncate">
                            {textureFilterLabel(entry.filter, entry.label)}
                          </span>
                          <span className="subblade-sub truncate">
                            {t("textures.cacheManager.textures", { count: entry.fileCount })}
                            {entry.keep ? (
                              <span className="texture-cache-tag" data-tone="keep">
                                {t("textures.cacheManager.kept")}
                              </span>
                            ) : reason ? (
                              <span className="texture-cache-tag">
                                {t(
                                  reason === "upscaler"
                                    ? "textures.cacheManager.otherUpscaler"
                                    : "textures.cacheManager.notInLibrary"
                                )}
                              </span>
                            ) : null}
                          </span>
                        </span>
                        <span className="texture-cache-size ml-auto shrink-0">
                          {formatTextureBytes(entry.bytes)}
                        </span>
                      </button>
                    </li>
                  </Fragment>
                );
              })}
            </ul>

            <div className="grid gap-[0.7em] text-[0.82em]">
              <section className="subblade-card">
                <h3 className="subblade-card-head m-0">{t("textures.cacheManager.summaryTitle")}</h3>
                <div className="subblade-card-body grid gap-[0.65em]">
                  <dl className="m-0 grid grid-cols-[auto_1fr] gap-x-[1em] gap-y-[0.25em]">
                    <dt>{t("textures.cacheManager.totalCached")}</dt>
                    <dd className="m-0 text-right">{formatTextureBytes(totalBytes)}</dd>
                    <dt>{t("textures.limit")}</dt>
                    <dd className="m-0 text-right">
                      {limitGb > 0 ? t("textures.limit.gb", { count: limitGb }) : t("textures.limit.none")}
                    </dd>
                    {freeBytes > 0 ? (
                      <>
                        <dt>{t("textures.cacheManager.freeOnDisk")}</dt>
                        <dd className="m-0 text-right">{formatTextureBytes(freeBytes)}</dd>
                      </>
                    ) : null}
                    <dt>{t("textures.cacheManager.selected")}</dt>
                    <dd className="m-0 text-right">
                      {selectedEntries.length > 0
                        ? t("textures.cacheManager.selectedSummary", {
                            count: selectedEntries.length,
                            size: formatTextureBytes(selectedBytes)
                          })
                        : t("textures.cacheManager.noneSelected")}
                    </dd>
                  </dl>
                  <div className="flex flex-wrap gap-[0.5em]">
                    <button type="button" className="texture-cache-button" onClick={toggleAll}>
                      {allSelected
                        ? t("textures.cacheManager.clearSelection")
                        : t("textures.cacheManager.selectAll")}
                    </button>
                    <button
                      type="button"
                      className="texture-cache-button"
                      disabled={running || selectedEntries.length === 0}
                      onClick={deleteSelected}
                    >
                      {selectedEntries.length > 0 ? deleteLabel : t("textures.cacheManager.deleteButton")}
                    </button>
                  </div>
                  {textureJob?.saving === "limit" || textureJob?.saving === "disk" ? (
                    <p className="m-0 text-[0.88em]" role="status">
                      {t(
                        textureJob.saving === "limit"
                          ? "textures.cacheManager.stoppedAtLimit"
                          : "textures.cacheManager.stoppedLowDisk"
                      )}
                    </p>
                  ) : null}
                  {running ? (
                    <p className="m-0 text-[0.88em] opacity-80">
                      {t("textures.cacheManager.busyHint")}
                    </p>
                  ) : null}
                </div>
              </section>

              {focused ? (
                <section className="subblade-card">
                  <h3 className="subblade-card-head m-0">
                    {focused.titleName || focused.titleFolder}
                  </h3>
                  <dl className="subblade-card-body m-0 grid grid-cols-[auto_1fr] gap-x-[1em] gap-y-[0.25em]">
                    <dt>{t("textures.cacheManager.upscaler")}</dt>
                    <dd className="m-0 text-right">{textureFilterLabel(focused.filter, focused.label)}</dd>
                    {focused.lastUsed ? (
                      <>
                        <dt>{t("textures.cacheManager.lastUsed")}</dt>
                        <dd className="m-0 text-right">
                          {formatDate(new Date(focused.lastUsed * 1000), { dateStyle: "medium" })}
                        </dd>
                      </>
                    ) : null}
                    <dt>{t("textures.cacheManager.files")}</dt>
                    <dd className="m-0 text-right">{focused.fileCount}</dd>
                    <dt>{t("textures.cacheManager.size")}</dt>
                    <dd className="m-0 text-right">{formatTextureBytes(focused.bytes)}</dd>
                  </dl>
                  {focused.generated ? (
                    <div className="subblade-card-body grid gap-[0.5em] pt-0">
                      <div>
                        <button type="button" className="texture-cache-button" onClick={() => toggleKeep(focused)}>
                          {keepLabel(focused)}
                        </button>
                      </div>
                      <p className="m-0 text-[0.88em] opacity-80">{t("textures.cacheManager.keepHint")}</p>
                    </div>
                  ) : null}
                </section>
              ) : null}

              <section className="subblade-card subblade-card--tall">
                <p className="subblade-card-body m-0">{t("textures.cacheManager.hint")}</p>
              </section>
            </div>
          </div>
        );
      }}
    </SubBlade>
  );
}
