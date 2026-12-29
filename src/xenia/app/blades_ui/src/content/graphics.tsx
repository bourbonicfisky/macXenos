import type { BladeDef } from "../ui/blade";
import type { MenuItem } from "../ui/blade-menu";
import { send, setCvar, type NativeState } from "../native";
import {
  Check,
  NextLaunchNote,
  Options,
  ResetGroup,
  Slider,
  TextField,
  Value,
  type Option
} from "../ui/settings-controls";
import { Aside, PaneAction } from "./parts";
import { showToast } from "../ui/toast";
import { openTextureCacheManager } from "../ui/texture-cache-manager";
import { formatTextureBytes } from "../ui/texture-format";
import { noticeTextureStorage } from "../ui/texture-storage-notice";
import { t } from "../i18n";
import {
  ConsoleCheck,
  ConsoleLockNote,
  ConsoleOptions,
  ConsoleValue
} from "../ui/console-controls";
import { rendererShown } from "./visibility";

const REFRESH: Option[] = [
  { value: true, get label() { return t("graphics.60Hz"); }, get short() { return t("graphics.60Hz"); }, recommended: true },
  { value: false, get label() { return t("graphics.unlocked"); }, get short() { return t("graphics.unlocked"); } }
];

// Caps for games with no frame rate of their own (limit_uncapped_games at
// uncapped_games_fps): the common display refresh rates.
const UNCAPPED_PRESETS = [60, 120, 180, 240];

const SCALES: Option[] = [
  { value: 1, label: "1x — 720p", short: "1x" },
  { value: 2, label: "2x — 1440p", short: "2x" },
  { value: 3, label: "3x — 2160p", short: "3x" }
];

const UPSCALER_LABELS: Record<string, Option> = {
  bilinear: { value: "bilinear", get label() { return t("graphics.bilinear"); }, get short() { return t("graphics.bilinear"); } },
  cas: { value: "cas", label: "AMD CAS", short: "CAS" },
  fsr: { value: "fsr", label: "AMD FSR 1.0", short: "FSR" },
  metalfx: { value: "metalfx", get label() { return t("graphics.metalfxSpatial"); }, short: "MetalFX", recommended: true },
  metalfx_temporal: { value: "metalfx_temporal", get label() { return t("graphics.metalfxTemporal"); }, get short() { return t("graphics.metalfxTemporalShort"); } }
};

const TEXTURE_FILTERS: Option[] = [
  { value: "", get label() { return t("common.off"); }, get short() { return t("common.off"); } },
  { value: "metalfx-2x", get label() { return t("textures.filter.metalfx"); }, get short() { return t("textures.filter.metalfx"); }, recommended: true },
  { value: "sharp-2x", get label() { return t("textures.filter.sharp"); }, get short() { return t("textures.filter.sharp"); } },
  { value: "coreml-2x", get label() { return t("textures.filter.coreml"); }, get short() { return t("textures.filter.coreml"); } }
];

const WINDOW_SIZING: Option[] = [
  { value: "scaled", get label() { return t("graphics.gameSize"); }, get short() { return t("graphics.gameSize"); } },
  { value: "actual", get label() { return t("graphics.exactPixels"); }, get short() { return t("graphics.exact"); } },
  { value: "off", get label() { return t("graphics.keepMySize"); }, get short() { return t("graphics.keep"); } }
];

const ASPECT_RATIO: Option[] = [
  {
    value: true,
    get label() { return t("graphics.screen.preserveAspect"); },
    get short() { return t("graphics.screen.preserveAspectShort"); },
    recommended: true
  },
  {
    value: false,
    get label() { return t("graphics.screen.fillScreen"); },
    get short() { return t("graphics.screen.fillScreenShort"); }
  }
];

export function graphics(state: NativeState): BladeDef {
  const upscalerValue = String(state.cvars.postprocess_scaling_and_sharpening?.value ?? "");
  const upscaler =
    upscalerValue === "" ||
    ((upscalerValue === "metalfx" || upscalerValue === "metalfx_temporal") &&
      !state.upscalers.includes(upscalerValue))
      ? "bilinear"
      : upscalerValue;
  const antialiasingValue = String(state.cvars.postprocess_antialiasing?.value ?? "");
  const antialiasing =
    antialiasingValue === "fxaa" || antialiasingValue === "fxaa_extreme" ? antialiasingValue : "none";
  const upscalers = state.upscalers.map((id) => UPSCALER_LABELS[id]).filter(Boolean);
  const vsync = state.cvars.vsync?.value !== false;
  const limit = Number(state.cvars.framerate_limit?.value ?? 0);
  const limitUncapped = state.cvars.limit_uncapped_games?.value === true;
  const uncappedFps = Number(state.cvars.uncapped_games_fps?.value ?? 60);
  // 0 stands for Unlimited and -1 for Custom; the rest are caps.
  const uncappedChoice = !limitUncapped
    ? 0
    : UNCAPPED_PRESETS.includes(uncappedFps)
      ? uncappedFps
      : -1;
  const uncappedLabel = !limitUncapped
    ? t("graphics.uncapped.unlimited")
    : t("graphics.uncapped.fps", { fps: uncappedFps });
  const scaleX = Number(state.cvars.draw_resolution_scale_x?.value ?? 1);
  const scaleY = Number(state.cvars.draw_resolution_scale_y?.value ?? 1);
  const metal4 = state.cvars.metal4?.value === true;
  const textureFilter = String(state.cvars.texture_generated_filter?.value ?? "");
  const textureFilterValue =
    TEXTURE_FILTERS.find((opt) => opt.value === textureFilter)?.short ??
    (textureFilter || t("common.off"));
  const texturePackName = String(state.cvars.texture_pack_name?.value ?? "");
  const texturePackPath = String(state.cvars.texture_pack_path?.value ?? "");
  const textureEffectivePath =
    texturePackPath || state.textureJob?.effectivePath || t("folder.default");
  const textureUpscalerModel = String(state.cvars.texture_upscaler_model?.value ?? "");
  const textureModels = state.textureJob?.models ?? [];
  const liveTextureModels = textureModels.filter((model) => !model.prescanHq);
  const prescanHqModels = textureModels.filter((model) => model.prescanHq);
  const installedPacks = state.textureJob?.installedPacks ?? [];
  const textureCacheBytes = state.textureJob?.cacheBytes ?? 0;
  const packOptions: Option[] = [
    { value: "", label: t("common.off"), short: t("common.off") },
    ...installedPacks.map((name) => ({ value: name, label: name, short: name }))
  ];
  if (texturePackName && !installedPacks.includes(texturePackName)) {
    packOptions.push({ value: texturePackName, label: texturePackName, short: texturePackName });
  }

  const menu: MenuItem[] = [
    {
      id: "texture-packs",
      label: t("textures.title"),
      glyph: "folder",
      value: <>{textureFilterValue}</>,
      heading: t("textures.title"),
      onOpen: noticeTextureStorage,
      detail: (
        <>
          <p>{t("textures.workflow")}</p>
          <p className="pref-group">{t("textures.filter")}</p>
          <Options
            name="texture_generated_filter"
            title={t("textures.filter")}
            options={TEXTURE_FILTERS}
            current={textureFilter}
            onChoose={(value) => {
              setCvar("texture_generated_filter", value);
              if (value !== "") setCvar("texture_auto_upscale", true);
            }}
          />
          <NextLaunchNote
            names={[
              "texture_pack_path",
              "texture_pack_name",
              "texture_generated_filter",
              "texture_auto_upscale",
              "texture_dump_png",
              "texture_upscaler_model",
              "texture_cache_limit_gb"
            ]}
          />
          {textureFilter === "coreml-2x" || state.textureJob?.phase === "downloading" || state.textureJob?.phase === "compiling" ? (
            <>
              <p className="pref-group">{t("textures.aiModels")}</p>
              {!state.textureJob?.hasInstalledModel && (
                <Aside>{t("textures.aiModelsHint")}</Aside>
              )}
              {liveTextureModels.map((model) => (
                <div key={model.id}>
                  <p>
                    <strong>{model.name}</strong> — {model.description}
                    {model.active ? ` (${t("textures.modelActive")})` : ""}
                  </p>
                  {!model.installed ? (
                    <PaneAction
                      disabled={Boolean(state.textureJob?.running)}
                      onSelect={() => send({ op: "textureInstallModel", modelId: model.id })}
                    >
                      {t("textures.installModel", { name: model.name, size: formatTextureBytes(model.sizeBytes) })}
                    </PaneAction>
                  ) : (
                    <>
                      {!model.active && (
                        <PaneAction
                          disabled={Boolean(state.textureJob?.running)}
                          onSelect={() => send({ op: "textureSelectModel", modelId: model.id })}
                        >
                          {t("textures.useModel", { name: model.name })}
                        </PaneAction>
                      )}
                      <PaneAction
                        disabled={Boolean(state.textureJob?.running)}
                        onSelect={() => send({ op: "textureRemoveModel", modelId: model.id })}
                      >
                        {t("textures.removeModel", { name: model.name })}
                      </PaneAction>
                    </>
                  )}
                </div>
              ))}
            </>
          ) : null}
          {!state.textureJob?.running && state.textureJob?.message ? (
            <p role="status">{state.textureJob.message}</p>
          ) : null}
          <p className="pref-group">{t("textures.precacheGroup")}</p>
          <p>{t("textures.precacheHint")}</p>
          <Aside>{t("textures.precacheBenefits")}</Aside>
          <Aside>{t("textures.storageWarning")}</Aside>
          {!state.console.editable && <Aside>{t("textures.stopGame")}</Aside>}
          <PaneAction
            disabled={!state.textureJob?.available || Boolean(state.textureJob?.running) || !state.console.editable}
            onSelect={() => send({ op: "textureScanGame" })}
          >
            {t("textures.scanGame")}
          </PaneAction>
          {prescanHqModels.length > 0 ? (
            <>
              <p className="pref-group">{t("textures.prescanHqModels")}</p>
              <Aside>{t("textures.prescanHqHint")}</Aside>
              {prescanHqModels.map((model) => (
                <div key={model.id}>
                  <p>
                    <strong>{model.name}</strong> — {model.description}
                    {model.active ? ` (${t("textures.modelActive")})` : ""}
                  </p>
                  {!model.installed ? (
                    <PaneAction
                      disabled={Boolean(state.textureJob?.running)}
                      onSelect={() => send({ op: "textureInstallModel", modelId: model.id })}
                    >
                      {t("textures.installModel", { name: model.name, size: formatTextureBytes(model.sizeBytes) })}
                    </PaneAction>
                  ) : (
                    <>
                      {!model.active && (
                        <PaneAction
                          disabled={Boolean(state.textureJob?.running)}
                          onSelect={() => send({ op: "textureSelectModel", modelId: model.id })}
                        >
                          {t("textures.useModel", { name: model.name })}
                        </PaneAction>
                      )}
                      <PaneAction
                        disabled={Boolean(state.textureJob?.running)}
                        onSelect={() => send({ op: "textureRemoveModel", modelId: model.id })}
                      >
                        {t("textures.removeModel", { name: model.name })}
                      </PaneAction>
                    </>
                  )}
                </div>
              ))}
            </>
          ) : null}
          <p className="pref-group">{t("textures.packsGroup")}</p>
          <PaneAction
            disabled={Boolean(state.textureJob?.running)}
            onSelect={() => send({ op: "textureImportPack" })}
          >
            {t("textures.importPack")}
          </PaneAction>
          {packOptions.length > 1 ? (
            <Options
              name="texture_pack_name"
              title={t("textures.custom")}
              options={packOptions}
              dropdown
              current={texturePackName}
            />
          ) : null}
          <p className="pref-group">{t("textures.storageGroup")}</p>
          <p className="m-0 text-sm">{t("textures.folder")}</p>
          <p className="m-0 break-all">{textureEffectivePath}</p>
          <div className="flex flex-wrap gap-[0.5em]">
            <PaneAction
              onSelect={() =>
                send({ op: "pickFolder", name: "texture_pack_path", title: t("textures.folder") })
              }
            >
              {t("folder.choose")}
            </PaneAction>
            <PaneAction
              disabled={!texturePackPath}
              onSelect={() => {
                send({ op: "reset", name: "texture_pack_path" });
                showToast(
                  t("toast.preferenceSaved"),
                  t("folder.toastDefault", { name: t("textures.folder") })
                );
              }}
            >
              {t("folder.useDefault")}
            </PaneAction>
            <PaneAction onSelect={() => send({ op: "textureReveal" })}>
              {t("textures.reveal")}
            </PaneAction>
          </div>
          <p className="m-0 text-sm">{t("textures.limit")}</p>
          <Options
            name="texture_cache_limit_gb"
            title={t("textures.limit")}
            options={[10, 25, 50, 100, 250, 0].map((count) => ({
              value: count,
              label: count ? t("textures.limit.gb", { count }) : t("textures.limit.none"),
              recommended: count === 50
            }))}
          />
          <Aside>{t("textures.limitHint")}</Aside>
          <PaneAction onSelect={openTextureCacheManager}>
            {textureCacheBytes > 0
              ? t("textures.manageCacheSized", { size: formatTextureBytes(textureCacheBytes) })
              : t("textures.manageCache")}
          </PaneAction>
          <p className="pref-group">{t("textures.advancedGroup")}</p>
          <Check name="texture_auto_upscale" label={t("textures.autoUpscale")} />
          <Check name="texture_dump_png" label={t("textures.dumpPng")} />
          <PaneAction
            disabled={!state.textureJob?.available || Boolean(state.textureJob?.running) || !state.console.editable}
            onSelect={() => send({ op: "textureScanOnly" })}
          >
            {t("textures.scanOnly")}
          </PaneAction>
          <PaneAction
            disabled={!state.textureJob?.available || Boolean(state.textureJob?.running) || !state.console.editable}
            onSelect={() => send({ op: "textureDumpScale" })}
          >
            {t("textures.dumpScale")}
          </PaneAction>
          <PaneAction
            disabled={!state.textureJob?.available || Boolean(state.textureJob?.running) || !state.console.editable}
            onSelect={() => send({ op: "textureDumpOnly" })}
          >
            {t("textures.dumpOnly")}
          </PaneAction>
          {textureFilter === "coreml-2x" ? (
            <>
              <p className="m-0 text-sm">{t("textures.model")}</p>
              {textureUpscalerModel ? (
                <p className="m-0 break-all">{textureUpscalerModel}</p>
              ) : null}
              <div className="flex flex-wrap gap-[0.5em]">
                <PaneAction
                  onSelect={() =>
                    send({
                      op: "pickFolder",
                      name: "texture_upscaler_model",
                      title: t("textures.model")
                    })
                  }
                >
                  {t("folder.choose")}
                </PaneAction>
                <PaneAction
                  disabled={!textureUpscalerModel}
                  onSelect={() => {
                    send({ op: "reset", name: "texture_upscaler_model" });
                    showToast(
                      t("toast.preferenceSaved"),
                      t("folder.toastDefault", { name: t("textures.model") })
                    );
                  }}
                >
                  {t("folder.useDefault")}
                </PaneAction>
              </div>
            </>
          ) : null}
          <NextLaunchNote names={["texture_pack_path","texture_pack_name","texture_generated_filter","texture_auto_upscale","texture_dump_png","texture_upscaler_model","texture_cache_limit_gb"]} />
        </>
      )
    },
    {
      id: "refresh",
      label: t("graphics.refreshRate"),
      glyph: "speed",
      value: <>{!vsync ? t("graphics.unlocked") : limit > 0 ? t("graphics.hertz", { count: limit }) : t("graphics.60Hz")}</>,
      heading: t("graphics.refreshRate"),
      detail: (
        <>
          <p>{t("graphics.refresh.detail")}</p>
          <Options
            name="vsync"
            title={t("graphics.refreshRate")}
            options={REFRESH}
            current={vsync && limit === 0 ? true : vsync ? -1 : false}
            onChoose={(value) => {
              setCvar("vsync", value);
              setCvar("framerate_limit", 0);
            }}
          />
          <Aside>{t("graphics.refresh.unlockedNote")}</Aside>
          <NextLaunchNote names={["vsync", "framerate_limit"]} />
        </>
      )
    },
    {
      id: "uncapped",
      label: t("graphics.uncapped.label"),
      glyph: "speed",
      value: <>{uncappedLabel}</>,
      heading: t("graphics.uncapped.label"),
      detail: (
        <>
          <p>{t("graphics.uncapped.body")}</p>
          <Options
            name="limit_uncapped_games"
            title={t("graphics.uncapped.label")}
            options={[
              { value: 0, label: t("graphics.uncapped.unlimited") },
              ...UNCAPPED_PRESETS.map((fps) => ({
                value: fps,
                label: t("graphics.uncapped.fps", { fps })
              })),
              { value: -1, label: t("graphics.uncapped.custom") }
            ]}
            current={uncappedChoice}
            onChoose={(value) => {
              const choice = Number(value);
              if (choice === 0) {
                setCvar("limit_uncapped_games", false);
                return;
              }
              setCvar("limit_uncapped_games", true);
              // Custom keeps a rate already set off the presets; otherwise it
              // starts from the common 144 Hz gaming refresh.
              if (choice > 0) setCvar("uncapped_games_fps", choice);
              else if (UNCAPPED_PRESETS.includes(uncappedFps)) setCvar("uncapped_games_fps", 144);
            }}
          />
          {uncappedChoice === -1 ? (
            <>
              <TextField
                name="uncapped_games_fps"
                title={t("graphics.uncapped.customField")}
                numeric
              />
              <Aside>{t("graphics.uncapped.customNote")}</Aside>
            </>
          ) : null}
        </>
      )
    },
    ...(state.metal4Supported
      ? [
          {
            id: "renderer",
            label: t("graphics.renderer.label"),
            glyph: "speed" as const,
            value: <>{metal4 ? "Metal 4" : "Metal 3"}</>,
            heading: t("graphics.renderer.label"),
            detail: (
              <>
                <p>{t("graphics.renderer.detail")}</p>
                <Options
                  name="metal4"
                  title={t("graphics.renderer.label")}
                  options={[
                    { value: "3", label: t("graphics.renderer.metal3") },
                    { value: "4", label: t("graphics.renderer.metal4") }
                  ]}
                  current={metal4 ? "4" : "3"}
                  onChoose={(value) => setCvar("metal4", value === "4")}
                />
                <NextLaunchNote names={["metal4"]} />
              </>
            )
          }
        ]
      : []),
    {
      id: "resolution",
      label: t("graphics.internalResolution"),
      glyph: "resolution",
      value: <>{scaleX === scaleY ? `${scaleX}x` : `${scaleX}x${scaleY}`}</>,
      heading: t("graphics.internalResolution"),
      detail: (
        <>
          <p>{t("graphics.resolution.detail")}</p>
          <Options
            name="draw_resolution_scale_x"
            title={t("graphics.internalResolution")}
            options={SCALES}
            dropdown
            current={scaleX === scaleY ? scaleX : -1}
            onChoose={(value) => {
              setCvar("draw_resolution_scale_x", value);
              setCvar("draw_resolution_scale_y", value);
            }}
          />
          <NextLaunchNote names={["draw_resolution_scale_x", "draw_resolution_scale_y"]} />
          <Aside>{t("graphics.resolution.cost")}</Aside>
          <Aside>{t("graphics.resolution.outputNote")}</Aside>
        </>
      )
    },
    {
      id: "video",
      label: t("graphics.videoOutput"),
      glyph: "monitor",
      value: <ConsoleValue id="resolution" />,
      heading: t("graphics.videoOutput"),
      detail: (
        <>
          <p>{t("graphics.video.detail")}</p>
          <p className="pref-group">{t("graphics.resolution")}</p>
          <ConsoleOptions id="resolution" />
          <ConsoleCheck id="widescreen" />
          <p className="pref-group">{t("graphics.region")}</p>
          <ConsoleOptions id="av_region" />
          <Aside>{t("graphics.video.note")}</Aside>
          <ConsoleLockNote />
        </>
      )
    },
    {
      id: "upscaling",
      label: t("graphics.upscaling"),
      glyph: "eye",
      value: <>{UPSCALER_LABELS[upscaler]?.short ?? upscaler}</>,
      heading: t("graphics.upscalingAndSharpening"),
      detail: (
        <>
          <p>{t("graphics.upscaling.detail")}</p>
          <Options
            name="postprocess_scaling_and_sharpening"
            title={t("graphics.upscaling")}
            options={upscalers}
            current={upscaler}
          />
          {upscaler === "metalfx" || upscaler === "metalfx_temporal" ? (
            <>
              <p className="pref-group">{t("graphics.metalfxSharpnessHint")}</p>
              <Slider
                name="postprocess_metalfx_sharpness"
                title={t("graphics.metalfxSharpness")}
                min={0}
                max={1}
                step={0.05}
              />
            </>
          ) : null}
          {upscaler === "metalfx_temporal" ? (
            <>
              <Check
                name="metal_temporal_jitter"
                label={t("graphics.metalfxTemporalJitter")}
              />
              <Aside>{t("graphics.metalfxTemporalJitterNote")}</Aside>
            </>
          ) : null}
          {upscaler === "metalfx" || upscaler === "metalfx_temporal" || upscaler === "bilinear" ? (
            <Check
              name="metal_lanczos_downscale"
              label={t("graphics.lanczosDownscale")}
            />
          ) : null}
          {upscaler === "fsr" ? (
            <>
              <p className="pref-group">{t("graphics.fsrSharpnessHint")}</p>
              <Slider
                name="postprocess_ffx_fsr_sharpness_reduction"
                title={t("graphics.fsrSharpnessReduction")}
                min={0}
                max={2}
                step={0.05}
              />
            </>
          ) : null}
          {upscaler === "fsr" || upscaler === "cas" ? (
            <>
              <p className="pref-group">{t("graphics.casExtraSharpness")}</p>
              <Slider
                name="postprocess_ffx_cas_additional_sharpness"
                title={t("graphics.casExtraSharpness")}
                min={0}
                max={1}
                step={0.05}
              />
            </>
          ) : null}
        </>
      )
    },
    {
      id: "antialiasing",
      label: t("graphics.antialiasing.label"),
      glyph: "eye",
      value: (
        <>
          {antialiasing === "fxaa"
            ? t("graphics.antialiasing.fxaaShort")
            : antialiasing === "fxaa_extreme"
              ? t("graphics.antialiasing.extremeShort")
              : t("common.off")}
        </>
      ),
      heading: t("graphics.antialiasing.label"),
      detail: (
        <>
          <p>{t("graphics.antialiasing.body")}</p>
          <Options
            name="postprocess_antialiasing"
            title={t("graphics.antialiasing.label")}
            options={[
              { value: "none", label: t("common.off") },
              {
                value: "fxaa",
                label: t("graphics.antialiasing.fxaa"),
                short: t("graphics.antialiasing.fxaaShort")
              },
              {
                value: "fxaa_extreme",
                label: t("graphics.antialiasing.extreme"),
                short: t("graphics.antialiasing.extremeShort")
              }
            ]}
            current={antialiasing}
          />
          <Aside>{t("graphics.antialiasing.aside")}</Aside>
        </>
      )
    },
    {
      id: "fps",
      label: t("graphics.fpsCounter"),
      glyph: "speed",
      value: <Value name="show_fps" />,
      heading: t("graphics.fpsCounter"),
      detail: (
        <>
          <p>{t("graphics.fps.detail")}</p>
          <Options
            name="show_fps"
            title={t("graphics.fpsCounter")}
            options={[
              { value: false, label: t("graphics.qos.off") },
              { value: true, label: t("graphics.unsetInputs.on") }
            ]}
          />
          <Aside>{t("graphics.fps.note")}</Aside>
          {state.cvars.show_fps?.value === true ? (
            <>
              <Check name="show_fps_renderer" label={t("graphics.fps.renderer")} />
              <Aside>{t("graphics.fps.rendererNote")}</Aside>
            </>
          ) : null}
        </>
      )
    },
    {
      id: "screen",
      label: t("graphics.screen"),
      glyph: "monitor",
      value: <Value name="present_letterbox" options={ASPECT_RATIO} />,
      heading: t("graphics.screen"),
      detail: (
        <>
          <p>{t("graphics.screen.detail")}</p>
          <p className="pref-group">{t("graphics.screen.aspectRatio")}</p>
          <Options name="present_letterbox" title={t("graphics.screen.aspectRatio")} options={ASPECT_RATIO} />
          <Check name="postprocess_dither" label={t("graphics.screen.dither")} />
          <Check name="fullscreen" label={t("graphics.startInFullScreen")} />
          <Check name="hide_cursor_on_idle" label={t("graphics.screen.hideCursor")} />
          <p className="pref-group">{t("graphics.windowSize.heading")}</p>
          <Options name="window_guest_resolution_mode" title={t("graphics.windowSize")} options={WINDOW_SIZING} />
          <NextLaunchNote names={["fullscreen", "window_guest_resolution_mode"]} />
        </>
      )
    }
  ];

  if (rendererShown(state, "metal")) {
    const unsetInputs: Option[] = [
      { value: "auto", label: t("graphics.unsetInputs.auto"), recommended: true },
      { value: "on", label: t("graphics.unsetInputs.on") },
      { value: "off", label: t("graphics.unsetInputs.off") }
    ];
    menu.push({
      id: "unset-inputs",
      label: t("graphics.unsetInputs.label"),
      glyph: "layers",
      value: <Value name="metal_unwritten_interpolators" options={unsetInputs} />,
      heading: t("graphics.unsetInputs.label"),
      detail: (
        <>
          <p>{t("graphics.unsetInputs.body")}</p>
          <Options
            name="metal_unwritten_interpolators"
            title={t("graphics.unsetInputs.label")}
            options={unsetInputs}
          />
          <Aside>{t("graphics.unsetInputs.aside")}</Aside>
        </>
      )
    });
  }

  // Guest-thread QoS (also under CPU). A Graphics row because it is the
  // single biggest frame-rate switch on Apple Silicon. Default "all" since
  // 6a14e43bc (M4 Pro Mafia II 35.6 -> 150.6, GTA IV 39.8 -> 60); 2026-10-15
  // M4 mini A/Bs: JC2 29.8 -> 27.5, RE5 13.7 -> 12.3; M1 Max: no loser.
  const qosPolicies: Option[] = [
    { value: "off", label: t("graphics.qos.off"), short: t("graphics.qos.off") },
    { value: "priority", label: t("graphics.qos.priority"), short: t("graphics.qos.priorityShort") },
    { value: "all", label: t("graphics.qos.all"), short: t("graphics.qos.allShort"), recommended: true }
  ];
  menu.push({
    id: "performance-cores",
    label: t("graphics.qos.label"),
    glyph: "chip",
    value: <Value name="guest_thread_qos" options={qosPolicies} />,
    heading: t("graphics.qos.label"),
    detail: (
      <>
        <p>{t("graphics.qos.body")}</p>
        <Options name="guest_thread_qos" title={t("graphics.qos.label")} options={qosPolicies} />
        <Aside>{t("graphics.qos.aside")}</Aside>
        <NextLaunchNote names={["guest_thread_qos"]} whenChanged />
      </>
    )
  });

  menu.push({
    id: "troubleshooting",
    label: t("graphics.troubleshooting"),
    glyph: "wrench",
    heading: t("graphics.switches"),
    detail: (
      <>
        <p>{t("graphics.troubleshooting.detail")}</p>
        {rendererShown(state, "metal") ? (
          <>
            <p className="pref-group">{t("graphics.metalRenderer")}</p>
            <Check name="metal_msaa_clear_fold" label={t("graphics.foldMultisampledClears")} />
            <Check name="metal_stencil_export" label={t("graphics.singlePassDepthStencil")} />
            <Check name="metal_resolve_span_coalesce" label={t("graphics.coalesceResolveRows")} />
            <Check name="metal_raster_sync_skip" label={t("graphics.skipUnchangedSyncs")} />
            <Check name="metal_raster_mark_skip" label={t("graphics.skipRedundantTileMarking")} />
            <Check name="metal_fsr_half_precision" label={t("graphics.fsrInHalfPrecision")} />
            <p className="pref-group">{t("graphics.experimental.heading")}</p>
            <p className="m-0">{t("graphics.experimental.rasterExportsBody")}</p>
            <p className="pref-group">{t("graphics.experimental.rasterExports")}</p>
            <Options
              name="metal_memexport_raster_mode"
              title={t("graphics.experimental.rasterExports")}
              options={[
                { value: "auto", label: t("graphics.experimental.auto"), recommended: true },
                { value: "on", label: t("graphics.experimental.on") },
                { value: "off", label: t("graphics.experimental.off") }
              ]}
            />
            <Aside>{t("graphics.experimental.rasterExportsAside")}</Aside>
            <p className="pref-group">{t("graphics.serialize.heading")}</p>
            <p className="m-0">{t("graphics.serialize.body")}</p>
            <Check name="metal_completion_wait_exports" label={t("graphics.serialize.label")} />
            <Aside>{t("graphics.serialize.aside")}</Aside>
          </>
        ) : null}
        <NextLaunchNote
          names={[
            "metal_msaa_clear_fold",
            "metal_stencil_export",
            "metal_resolve_span_coalesce",
            "metal_raster_sync_skip",
            "metal_raster_mark_skip",
            "metal_fsr_half_precision",
            "metal_memexport_raster_mode"
          ]}
        />
        <ResetGroup
          title={t("graphics.switches")}
          names={[
            "metal_msaa_clear_fold",
            "metal_stencil_export",
            "metal_resolve_span_coalesce",
            "metal_raster_sync_skip",
            "metal_raster_mark_skip",
            "metal_fsr_half_precision",
            "metal_memexport_raster_mode",
            "metal_completion_wait_exports"
          ]}
        />
      </>
    )
  });

  return { id: "graphics", label: t("graphics.tab"), title: t("graphics.title"), tone: "teal", menu };
}
