import { useEffect, useMemo, useState } from "react";
import { useNative, type AchievementItem, type AchievementTitle } from "../native";
import type { BladeTone } from "./blade";
import { Glyph } from "./glyph";
import { playSound } from "./sound";
import { openSubBlade, SubBlade, useSubBladeOpen } from "./sub-blade";
import { useCosmicAchievement } from "./cosmic-achievement";
import { showToast } from "./toast";
import { formatDate, formatTime, t, type MessageKey } from "../i18n";

/**
 * Achievements: per-game Xbox 360 achievement browser on a sub-blade from the
 * left. Level 1 lists played games with achievements; A opens a game's full
 * achievement list with icons, descriptions, gamerscore, and unlock dates.
 * Y filters All / Unlocked / Locked, X toggles revealing secret achievements,
 * and B goes back a level (then closes).
 */

let requestedTitleId: string | null = null;

export function openAchievements(titleId?: string) {
  requestedTitleId = titleId ? titleId.toUpperCase() : null;
  openSubBlade("achievements");
}

function hashTitleId(): string | null {
  if (typeof window === "undefined") return null;
  const parts = window.location.hash.replace("#", "").split("/");
  if (parts[0] === "achievements" && parts[1]) {
    return parts[1].toUpperCase();
  }
  return null;
}

const FILTERS = ["all", "unlocked", "locked"] as const;
type Filter = (typeof FILTERS)[number];
const FILTER_LABEL: Record<Filter, MessageKey> = {
  all: "achievements.filter.all",
  unlocked: "achievements.filter.unlocked",
  locked: "achievements.filter.locked"
};

function formatUnlockMoment(unixSeconds: number): string {
  if (!unixSeconds) return t("achievements.unlockedOffline");
  const date = new Date(unixSeconds * 1000);
  return t("achievements.unlockedOn", {
    date: formatDate(date, { month: "short", day: "numeric", year: "numeric" }),
    time: formatTime(date)
  });
}

function displayTitle(item: AchievementItem, showSecrets: boolean): string {
  if (item.unlocked || showSecrets || !item.secret) {
    return item.name || t("achievements.untitled", { id: item.id });
  }
  return t("achievements.secretTitle");
}

function displayDescription(item: AchievementItem, showSecrets: boolean): string {
  if (item.unlocked || showSecrets) {
    return item.description || item.unachieved || t("achievements.noDescription");
  }
  if (item.secret) {
    return t("achievements.secretDescription");
  }
  return item.unachieved || item.description || t("achievements.noDescription");
}

function GamerscoreCoin({ value, max }: { value: number; max?: number }) {
  return (
    <span className="game-score inline-flex items-center gap-[0.25em] whitespace-nowrap">
      {max !== undefined ? `${value} / ${max}` : value}
      <span className="gamerscore-g" aria-label={t("allGames.gamerscore")}>
        G
      </span>
    </span>
  );
}

export function Achievements({ tone }: { tone: BladeTone }) {
  const { achievementTitles, profiles } = useNative();
  const awards = useCosmicAchievement(profiles);
  const isOpen = useSubBladeOpen("achievements");
  const player = profiles.find((profile) => profile.slot === 0);

  const [selectedTitleId, setSelectedTitleId] = useState<string | null>(null);
  const [filter, setFilter] = useState<Filter>("all");
  const [showSecrets, setShowSecrets] = useState(false);
  const [focusedIndex, setFocusedIndex] = useState(0);

  // Sync any deep-linked or programmatically requested titleId when opening.
  useEffect(() => {
    if (!isOpen) return;
    const wanted = requestedTitleId ?? hashTitleId();
    requestedTitleId = null;
    if (wanted && achievementTitles.some((entry) => entry.titleId.toUpperCase() === wanted)) {
      setSelectedTitleId(wanted);
    } else if (!wanted) {
      setSelectedTitleId(null);
    }
    setFilter("all");
    setShowSecrets(false);
    setFocusedIndex(0);
  }, [isOpen, achievementTitles]);

  const selectedTitle: AchievementTitle | null = useMemo(() => {
    if (!selectedTitleId) return null;
    return achievementTitles.find((entry) => entry.titleId.toUpperCase() === selectedTitleId) ?? null;
  }, [achievementTitles, selectedTitleId]);

  const filteredItems = useMemo(() => {
    if (!selectedTitle) return [];
    if (filter === "unlocked") return selectedTitle.items.filter((item) => item.unlocked);
    if (filter === "locked") return selectedTitle.items.filter((item) => !item.unlocked);
    return selectedTitle.items;
  }, [selectedTitle, filter]);

  const hasLockedSecrets = useMemo(
    () => Boolean(selectedTitle?.items.some((item) => item.secret && !item.unlocked)),
    [selectedTitle]
  );

  const totals = useMemo(() => {
    let unlocked = 0;
    let total = 0;
    let score = 0;
    let maxScore = 0;
    for (const title of achievementTitles) {
      unlocked += title.unlocked;
      total += title.total;
      score += title.score;
      maxScore += title.maxScore;
    }
    return { unlocked, total, score, maxScore };
  }, [achievementTitles]);

  const cycleFilter = () => {
    if (!selectedTitle || !selectedTitle.items.length) return;
    const next = FILTERS[(FILTERS.indexOf(filter) + 1) % FILTERS.length];
    setFilter(next);
    playSound("toggle");
    showToast(selectedTitle.name, t(FILTER_LABEL[next]), { sound: false });
  };

  const toggleSecrets = () => {
    if (!hasLockedSecrets) return;
    const next = !showSecrets;
    setShowSecrets(next);
    playSound("toggle");
    showToast(
      t("achievements.title"),
      t(next ? "achievements.secretsShown" : "achievements.secretsHidden"),
      { sound: false }
    );
  };

  const count = selectedTitle ? filteredItems.length : achievementTitles.length;
  const focusedTitle = !selectedTitle ? achievementTitles[focusedIndex] : selectedTitle;
  const focusedItem = selectedTitle ? filteredItems[focusedIndex] : undefined;

  return (
    <SubBlade
      id="achievements"
      side="left"
      tone={tone}
      title={selectedTitle ? selectedTitle.name : t("achievements.title")}
      tabLabel={player?.gamertag ? t("achievements.tab.player", { name: player.gamertag }) : t("achievements.tab")}
      count={count}
      resetKey={`${selectedTitle?.titleId ?? "root"}:${filter}`}
      onFocusChange={setFocusedIndex}
      onActivate={(index) => {
        if (!selectedTitle) {
          const picked = achievementTitles[index];
          if (!picked) return;
          setSelectedTitleId(picked.titleId.toUpperCase());
          setFilter("all");
          setShowSecrets(false);
          setFocusedIndex(0);
        }
      }}
      onBack={() => {
        if (selectedTitle) {
          setSelectedTitleId(null);
          setFilter("all");
          setShowSecrets(false);
          setFocusedIndex(0);
          return true;
        }
        return false;
      }}
      onY={selectedTitle && selectedTitle.items.length ? cycleFilter : undefined}
      onX={selectedTitle && hasLockedSecrets ? toggleSecrets : undefined}
      legend={() => ({
        left: selectedTitle
          ? [
              ...(selectedTitle.items.length
                ? [{ button: "y" as const, label: t("achievements.filter", { kind: t(FILTER_LABEL[filter]) }), onClick: cycleFilter }]
                : []),
              ...(hasLockedSecrets
                ? [
                    {
                      button: "x" as const,
                      label: t(showSecrets ? "achievements.hideSecrets" : "achievements.revealSecrets"),
                      onClick: toggleSecrets
                    }
                  ]
                : [])
            ]
          : [],
        right: [
          { button: "b", label: t("legend.back") },
          ...(!selectedTitle && achievementTitles.length ? [{ button: "a" as const, label: t("legend.select") }] : [])
        ]
      })}
      empty={!selectedTitle && awards.length ? null :
        <div className="subblade-empty grid justify-items-center gap-[0.6em] px-[2em] py-[4em] text-center">
          <p className="m-0">
            {selectedTitle
              ? t("achievements.filterEmpty", { kind: t(FILTER_LABEL[filter]).toLowerCase() })
              : player
                ? t("achievements.empty")
                : t("achievements.signInRequired")}
          </p>
        </div>
      }
    >
      {(rowProps, focus) => {
        if (!selectedTitle) {
          const badges = awards.map(({ xuid, gamertag, when, icon }) => (
            <div key={xuid} className="subblade-card ach-card flex items-center gap-[0.75em]">
              <img className="ach-icon" src={icon} alt="" />
              <div className="grid min-w-0 gap-[0.15em]">
                <span className="subblade-sub truncate">{t("profiles.picker.macxenos")} · {gamertag}</span>
                <strong>{t("achievements.cosmic")}</strong>
                <span className="subblade-sub">{formatUnlockMoment(when)}</span>
              </div>
            </div>
          ));
          if (!achievementTitles.length && badges.length) return <div className="grid gap-2">{badges}</div>;
          const current = achievementTitles[focus] ?? focusedTitle;
          const pct = current && current.total ? Math.round((current.unlocked / current.total) * 100) : 0;
          return (
            <div className="grid grid-cols-1 items-start gap-x-[clamp(16px,2.6%,40px)] gap-y-[1em] min-[860px]:grid-cols-[minmax(0,1.2fr)_minmax(0,0.9fr)]">
              <ul className="subblade-list m-0 grid list-none p-0" aria-label={t("achievements.title")}>
                {achievementTitles.map((entry, index) => (
                  <li key={entry.titleId} className="subblade-item">
                    <button type="button" {...rowProps(index)}>
                      {entry.icon ? (
                        <img className="game-icon" src={entry.icon} alt="" />
                      ) : (
                        <Glyph name="star" />
                      )}
                      <span className="grid min-w-0">
                        <span className="subblade-name truncate">{entry.name}</span>
                        <span className="subblade-sub truncate">
                          {t("allGames.achievements", { unlocked: entry.unlocked, total: entry.total })}
                        </span>
                      </span>
                      <GamerscoreCoin value={entry.score} max={entry.maxScore} />
                    </button>
                  </li>
                ))}
              </ul>

              <div className="grid gap-[0.8em] pt-[0.2em]">
                {current ? (
                  <div className="subblade-card ach-card grid gap-[0.55em]">
                    <div className="flex items-center gap-[0.75em]">
                      {current.icon ? (
                        <img className="game-icon" src={current.icon} alt="" />
                      ) : (
                        <Glyph name="star" />
                      )}
                      <div className="grid min-w-0 gap-[0.15em]">
                        <p className="m-0 font-semibold leading-tight">{current.name}</p>
                        <p className="subblade-sub m-0">{current.titleId}</p>
                      </div>
                    </div>
                    <div className="ach-bar" aria-hidden="true">
                      <span className="ach-bar-fill" style={{ width: `${pct}%` }} />
                    </div>
                    <div className="flex items-center justify-between gap-[0.6em] text-[0.85em]">
                      <span>{t("allGames.achievements", { unlocked: current.unlocked, total: current.total })}</span>
                      <GamerscoreCoin value={current.score} max={current.maxScore} />
                    </div>
                  </div>
                ) : null}

                {badges}
                <div className="subblade-card ach-card grid gap-[0.35em]">
                  <p className="m-0 text-[0.85em] opacity-90">
                    {t("achievements.summary", {
                      games: achievementTitles.length,
                      unlocked: totals.unlocked,
                      total: totals.total
                    })}
                  </p>
                  <div className="flex items-center justify-between gap-[0.6em] text-[0.85em]">
                    <span className="subblade-sub">{t("achievements.totalGamerscore")}</span>
                    <GamerscoreCoin value={totals.score} max={totals.maxScore} />
                  </div>
                </div>
              </div>
            </div>
          );
        }

        const item = filteredItems[focus] ?? focusedItem;
        const pct = selectedTitle.total
          ? Math.round((selectedTitle.unlocked / selectedTitle.total) * 100)
          : 0;

        return (
          <div className="grid grid-cols-1 items-start gap-x-[clamp(16px,2.6%,40px)] gap-y-[1em] min-[860px]:grid-cols-[minmax(0,1.2fr)_minmax(0,0.9fr)]">
            <ul className="subblade-list m-0 grid list-none p-0" aria-label={selectedTitle.name}>
              {filteredItems.map((entry, index) => {
                const showIcon = Boolean(entry.icon) && (entry.unlocked || showSecrets || !entry.secret);
                return (
                  <li key={entry.id} className="subblade-item">
                    <button type="button" {...rowProps(index)}>
                      {showIcon ? (
                        <img
                          className="ach-icon"
                          data-locked={!entry.unlocked || undefined}
                          src={entry.icon}
                          alt=""
                        />
                      ) : (
                        <span className="ach-icon ach-icon-fallback" data-locked={!entry.unlocked || undefined}>
                          <Glyph name="star" />
                        </span>
                      )}
                      <span className="grid min-w-0">
                        <span className="subblade-name truncate">{displayTitle(entry, showSecrets)}</span>
                        <span className="subblade-sub truncate">
                          {entry.unlocked
                            ? formatUnlockMoment(entry.unlockTime)
                            : entry.secret && !showSecrets
                              ? t("achievements.secretBadge")
                              : t("achievements.locked")}
                        </span>
                      </span>
                      <GamerscoreCoin value={entry.gamerscore} />
                    </button>
                  </li>
                );
              })}
            </ul>

            <div className="grid gap-[0.8em] pt-[0.2em]">
              {item ? (
                <div className="subblade-card ach-card grid gap-[0.65em]">
                  <div className="flex items-start gap-[0.8em]">
                    {item.icon && (item.unlocked || showSecrets || !item.secret) ? (
                      <img
                        className="ach-icon ach-icon--large"
                        data-locked={!item.unlocked || undefined}
                        src={item.icon}
                        alt=""
                      />
                    ) : (
                      <span className="ach-icon ach-icon--large ach-icon-fallback" data-locked={!item.unlocked || undefined}>
                        <Glyph name="star" />
                      </span>
                    )}
                    <div className="grid min-w-0 flex-1 gap-[0.25em]">
                      <p className="m-0 font-semibold leading-tight">{displayTitle(item, showSecrets)}</p>
                      <div className="flex flex-wrap items-center gap-[0.5em]">
                        <GamerscoreCoin value={item.gamerscore} />
                        <span className="game-content-badge">
                          {item.unlocked
                            ? t("achievements.status.unlocked")
                            : item.secret
                              ? t("achievements.secretBadge")
                              : t("achievements.locked")}
                        </span>
                      </div>
                    </div>
                  </div>
                  <p className="m-0 text-[0.9em] leading-snug">{displayDescription(item, showSecrets)}</p>
                  {item.unlocked ? (
                    <p className="subblade-sub m-0 text-[0.8em]">{formatUnlockMoment(item.unlockTime)}</p>
                  ) : null}
                </div>
              ) : null}

              <div className="subblade-card ach-card grid gap-[0.45em]">
                <div className="flex items-center justify-between gap-[0.6em] text-[0.85em]">
                  <span className="font-semibold">{selectedTitle.name}</span>
                  <span>{pct}%</span>
                </div>
                <div className="ach-bar" aria-hidden="true">
                  <span className="ach-bar-fill" style={{ width: `${pct}%` }} />
                </div>
                <div className="flex items-center justify-between gap-[0.6em] text-[0.85em]">
                  <span className="subblade-sub">
                    {t("allGames.achievements", {
                      unlocked: selectedTitle.unlocked,
                      total: selectedTitle.total
                    })}
                  </span>
                  <GamerscoreCoin value={selectedTitle.score} max={selectedTitle.maxScore} />
                </div>
              </div>
            </div>
          </div>
        );
      }}
    </SubBlade>
  );
}
