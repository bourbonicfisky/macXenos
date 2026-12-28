import { send, useNative } from "../native";
import { t } from "../i18n";

/**
 * Floating bottom progress bar shown across all blades whenever a texture
 * upscaling, prescan, or AI model installation job is active. Emulation and
 * game launches stay paused while this bar is visible.
 */
export function TextureProgressBar() {
  const { textureJob } = useNative();
  if (!textureJob?.running) return null;

  const total = textureJob.total ?? 0;
  const completed = Math.min(textureJob.completed ?? 0, total > 0 ? total : 0);
  const determinate = total > 0;
  const percent = determinate ? Math.max(0, Math.min(100, Math.round((completed / total) * 100))) : 0;
  const counter = determinate
    ? textureJob.phase === "downloading" || textureJob.phase === "compiling"
      ? `${percent}%`
      : `${completed} / ${total}`
    : null;

  return (
    <div
      className="texture-bar-region pointer-events-none fixed inset-x-0 z-[45] flex justify-center"
      role="status"
      aria-live="polite"
    >
      <div className="texture-bar pointer-events-auto flex w-full max-w-[820px] items-center gap-[0.9em]">
        <div className="grid min-w-0 flex-1 gap-[0.3em]">
          <div className="flex items-baseline justify-between gap-[0.75em]">
            <span className="texture-bar-message truncate">
              {textureJob.message || t("textures.working")}
            </span>
            {counter ? <span className="texture-bar-count shrink-0">{counter}</span> : null}
          </div>
          <div
            className="texture-bar-track"
            role="progressbar"
            aria-label={t("textures.working")}
            aria-valuemin={0}
            aria-valuemax={determinate ? total : undefined}
            aria-valuenow={determinate ? completed : undefined}
          >
            <div
              className={`texture-bar-fill${determinate ? "" : " texture-bar-fill--indeterminate"}`}
              style={determinate ? { width: `${percent}%` } : undefined}
            />
          </div>
          <span className="texture-bar-note truncate">{t("textures.emulationPausedBar")}</span>
        </div>
        <button
          type="button"
          className="texture-bar-cancel shrink-0"
          onClick={() => send({ op: "textureCancel" })}
        >
          {t("textures.cancel")}
        </button>
      </div>
    </div>
  );
}
