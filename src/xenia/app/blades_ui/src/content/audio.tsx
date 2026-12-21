import type { BladeDef } from "../ui/blade";
import { send, useNative, type NativeState } from "../native";
import { NextLaunchNote, Options, Slider, Toggle, Value, type Option } from "../ui/settings-controls";
import { Aside } from "./parts";
import { t } from "../i18n";

// "any" uses native CoreAudio on macOS (supporting device selection, 5.1 LPCM,
// AC-3 passthrough, and speaker test); "sdl" falls back to stereo-only SDL.
const OUTPUTS: Option[] = [
  { value: "any", get label() { return t("audio.coreaudio"); }, get short() { return t("audio.coreaudio"); }, recommended: true },
  { value: "sdl", get label() { return t("audio.sdl"); }, get short() { return t("audio.sdl"); } },
  { value: "nop", get label() { return t("home.gameFolders.none"); }, get short() { return t("home.gameFolders.none"); } }
];

/** The console's music player, while a game is using it. */
function MusicPlayerControls() {
  const { musicPlayer, titleOpen } = useNative();
  if (!musicPlayer.available) return null;
  if (!titleOpen || musicPlayer.state === "idle") {
    return <Aside>{t("audio.music.empty")}</Aside>;
  }
  const playing = musicPlayer.state === "playing";
  return (
    <>
      <p className="pref-group">{playing ? t("audio.playing") : t("audio.paused")}</p>
      <div className="flex flex-wrap gap-[0.5em]">
        <button
          type="button"
          className="pref-option rounded-row inline-flex min-h-[2.2em] cursor-pointer items-center px-[0.85em]"
          onClick={() => send({ op: "music", id: "previous" })}
        >
          {t("audio.previous")}
        </button>
        <button
          type="button"
          className="pref-option rounded-row inline-flex min-h-[2.2em] cursor-pointer items-center px-[0.85em]"
          onClick={() => send({ op: "music", id: playing ? "pause" : "resume" })}
        >
          {playing ? t("audio.pause") : t("audio.play")}
        </button>
        <button
          type="button"
          className="pref-option rounded-row inline-flex min-h-[2.2em] cursor-pointer items-center px-[0.85em]"
          onClick={() => send({ op: "music", id: "next" })}
        >
          {t("audio.next")}
        </button>
      </div>
      <p className="pref-group">{t("volume.label")}</p>
      <div className="flex flex-wrap gap-[0.5em]" role="radiogroup" aria-label={t("audio.musicVolume")}>
        {[0.25, 0.5, 0.75, 1].map((level) => (
          <button
            key={level}
            type="button"
            role="radio"
            aria-checked={Math.abs(musicPlayer.volume - level) < 0.05}
            className="pref-option rounded-row inline-flex min-h-[2.2em] cursor-pointer items-center px-[0.85em]"
            onClick={() => send({ op: "music", id: "volume", value: level })}
          >
            {Math.round(level * 100)}%
          </button>
        ))}
      </div>
    </>
  );
}

const DECODERS: Option[] = [
  { value: "new", get label() { return t("audio.new"); }, get short() { return t("audio.new"); } },
  { value: "old", get label() { return t("audio.previous"); }, get short() { return t("audio.previous"); } },
  { value: "master", get label() { return t("audio.original"); }, get short() { return t("audio.original"); } },
  { value: "fake", get label() { return t("audio.silent"); }, get short() { return t("audio.silent"); } }
];

const SURROUND_MODES: Option[] = [
  { value: "auto", get label() { return t("controller.automatic"); }, get short() { return t("controller.automatic"); }, recommended: true },
  { value: "stereo", get label() { return t("audio.surround.stereo"); }, get short() { return t("audio.surround.stereo"); } },
  { value: "pcm51", get label() { return t("audio.surround.pcm51"); }, get short() { return t("audio.surround.pcm51"); } },
  { value: "ac3", get label() { return t("audio.surround.ac3"); }, get short() { return t("audio.surround.ac3"); } }
];

const SPEAKER_SLOTS = [
  { index: 0, key: "audio.channelMap.fl" as const },
  { index: 1, key: "audio.channelMap.fr" as const },
  { index: 2, key: "audio.channelMap.c" as const },
  { index: 3, key: "audio.channelMap.lfe" as const },
  { index: 4, key: "audio.channelMap.bl" as const },
  { index: 5, key: "audio.channelMap.br" as const }
];

function parseChannelMap(raw: string): number[] | null {
  const trimmed = raw.trim().toLowerCase();
  if (!trimmed || trimmed === "auto" || trimmed === "default" || trimmed === "off") {
    return null;
  }
  const parts = trimmed.split(",").map((s) => Number.parseInt(s.trim(), 10));
  if (parts.length !== 6 || parts.some((n) => !Number.isFinite(n) || n < 0 || n > 256)) {
    return null;
  }
  return parts;
}

function defaultChannelMapFor(channels: number): number[] {
  if (channels >= 6) return [1, 2, 3, 4, 5, 6];
  if (channels >= 4) return [1, 2, 0, 0, 3, 4];
  return [1, Math.min(2, Math.max(1, channels)), 0, 0, 0, 0];
}

function formatOutputChannel(ch: number, names?: string[]): string {
  if (ch <= 0) return t("common.off");
  const customName = names?.[ch - 1]?.trim();
  const base = t("audio.microphone.channelNumber", { number: ch });
  return customName ? `${ch} · ${customName}` : base;
}

function ChannelMapControls({
  raw,
  device,
  activeSpeaker
}: {
  raw: string;
  device?: NativeState["audioOutputs"][number];
  activeSpeaker: number;
}) {
  const hwChannels = Math.max(2, Math.min(device?.channels ?? 2, 64));
  const parsed = parseChannelMap(raw);
  const isCustom = parsed !== null;
  const mapping = parsed ?? defaultChannelMapFor(hwChannels);

  const commit = (next: number[]) => {
    send({ op: "set", name: "audio_channel_map", value: next.join(",") });
  };

  const stepSlot = (slot: number, delta: number) => {
    const next = [...mapping];
    const span = hwChannels + 1; // 0 (Off) .. hwChannels
    next[slot] = (next[slot] + delta + span) % span;
    commit(next);
  };

  return (
    <>
      <p className="pref-group">{t("audio.channelMap")}</p>
      <div className="flex flex-wrap gap-[0.5em]" role="radiogroup" aria-label={t("audio.channelMap")}>
        <button
          type="button"
          role="radio"
          aria-checked={!isCustom}
          className="pref-option rounded-row inline-flex min-h-[2.2em] cursor-pointer items-center px-[0.85em]"
          onClick={() => send({ op: "set", name: "audio_channel_map", value: "auto" })}
        >
          {t("controller.automatic")}
        </button>
        <button
          type="button"
          role="radio"
          aria-checked={isCustom}
          className="pref-option rounded-row inline-flex min-h-[2.2em] cursor-pointer items-center px-[0.85em]"
          onClick={() => {
            if (!isCustom) {
              commit(defaultChannelMapFor(hwChannels));
            }
          }}
        >
          {t("audio.channelMap.custom")}
        </button>
      </div>
      {isCustom ? (
        <>
          <Aside>{t("audio.channelMap.detail")}</Aside>
          <div className="mt-[0.5em] flex flex-col gap-[0.4em]">
            {SPEAKER_SLOTS.map(({ index, key }) => {
              const label = t(key);
              const ch = mapping[index];
              const chLabel = formatOutputChannel(ch, device?.channelNames);
              const isPlaying = activeSpeaker === index;
              return (
                <div
                  key={key}
                  className={`flex items-center justify-between gap-[0.6em] rounded-[0.35em] px-[0.35em] py-[0.15em] ${
                    isPlaying ? "bg-white/15 font-semibold" : ""
                  }`}
                >
                  <span className="text-[0.95em] opacity-90">
                    {isPlaying ? "● " : ""}
                    {label}
                  </span>
                  <div className="flex items-center gap-[0.35em]">
                    <button
                      type="button"
                      className="pref-option rounded-row inline-flex min-h-[2em] min-w-[2em] cursor-pointer items-center justify-center px-[0.5em]"
                      aria-label={`${label} −`}
                      onClick={() => stepSlot(index, -1)}
                    >
                      −
                    </button>
                    <span className="min-w-[8.5em] text-center text-[0.9em]">{chLabel}</span>
                    <button
                      type="button"
                      className="pref-option rounded-row inline-flex min-h-[2em] min-w-[2em] cursor-pointer items-center justify-center px-[0.5em]"
                      aria-label={`${label} +`}
                      onClick={() => stepSlot(index, 1)}
                    >
                      +
                    </button>
                  </div>
                </div>
              );
            })}
          </div>
        </>
      ) : null}
    </>
  );
}

function SpeakerTestControl({
  speakerTest,
  surroundMode
}: {
  speakerTest?: NativeState["speakerTest"];
  surroundMode: string;
}) {
  const running = Boolean(speakerTest?.running);
  const channel = running ? (speakerTest?.channel ?? -1) : -1;
  const lockingAc3 = running && channel === -2;
  const activeSlot = SPEAKER_SLOTS.find((s) => s.index === channel);
  const mode = speakerTest?.mode ?? "";
  const requestedAc3 = Boolean(speakerTest?.requestedAc3);
  const startLabel = surroundMode === "ac3" ? t("audio.speakerTest.startAc3") : t("audio.speakerTest.start");

  let statusNote: string | null = null;
  if (mode === "ac3") {
    statusNote = t("audio.speakerTest.modeAc3");
  } else if (mode === "failed") {
    statusNote = t("audio.speakerTest.failed");
  } else if (requestedAc3 && mode === "pcm51") {
    statusNote = t("audio.speakerTest.ac3FallbackPcm51");
  } else if (requestedAc3 && mode === "stereo") {
    statusNote = t("audio.speakerTest.ac3FallbackStereo");
  }

  return (
    <>
      <div className="mt-[0.65em] flex flex-wrap items-center gap-[0.65em]">
        <button
          type="button"
          className="pref-option rounded-row inline-flex min-h-[2.2em] cursor-pointer items-center px-[0.9em]"
          aria-pressed={running}
          onClick={() => send({ op: "speakerTest", action: running ? "stop" : "start" })}
        >
          {running ? t("audio.speakerTest.stop") : startLabel}
        </button>
        {lockingAc3 ? (
          <span className="text-[0.9em] opacity-90">{t("audio.speakerTest.lockingAc3")}</span>
        ) : running && activeSlot ? (
          <span className="text-[0.9em] opacity-90">
            {t("audio.speakerTest.playing", { speaker: t(activeSlot.key) })}
          </span>
        ) : null}
      </div>
      {statusNote ? <Aside>{statusNote}</Aside> : null}
    </>
  );
}

function OutputDeviceStatus({ current, state }: { current: string; state: NativeState }) {
  const lower = current.toLowerCase();
  if (lower === "" || lower === "default") {
    const def = state.audioOutputs.find((d) => d.isDefault) ?? state.audioOutputs[0];
    if (def) {
      return <Aside>{t("audio.microphone.autoDetected", { name: def.name })}</Aside>;
    }
    return null;
  }
  const present = state.audioOutputs.some((d) => d.name.toLowerCase() === lower);
  if (!present) {
    return <Aside>{t("audio.output.disconnected")}</Aside>;
  }
  return null;
}

function SurroundStatus({ mode, device }: { mode: string; device?: NativeState["audioOutputs"][number] }) {
  if (mode === "ac3") {
    if (device && device.supportsPassthrough === false) {
      return <Aside>{t("audio.surround.ac3Unsupported")}</Aside>;
    }
    return <Aside>{t("audio.surround.ac3Note")}</Aside>;
  }
  if (mode === "pcm51" && device && (device.channels ?? 2) < 6) {
    return <Aside>{t("audio.surround.pcm51Unsupported")}</Aside>;
  }
  return null;
}

function MicrophoneStatus({ current, state }: { current: string; state: NativeState }) {
  const lower = current.toLowerCase();
  if (lower === "none" || lower === "off") return null;
  if (lower === "" || lower === "auto") {
    const usb = state.audioInputs.find((d) => d.isUsbMic);
    if (usb) {
      return <Aside>{t("audio.microphone.autoDetected", { name: usb.name })}</Aside>;
    }
    return <Aside>{t("audio.microphone.autoNone")}</Aside>;
  }
  if (lower === "default") {
    const def = state.audioInputs.find((d) => d.isDefault) ?? state.audioInputs[0];
    if (def) {
      return <Aside>{t("audio.microphone.autoDetected", { name: def.name })}</Aside>;
    }
    return <Aside>{t("audio.microphone.disconnected")}</Aside>;
  }
  const present = state.audioInputs.some((d) => d.name.toLowerCase() === lower);
  if (!present) {
    return <Aside>{t("audio.microphone.disconnected")}</Aside>;
  }
  return null;
}

export function audio(state: NativeState): BladeDef {
  const apuRaw = String(state.cvars.apu?.value ?? "any").toLowerCase();
  const output = apuRaw === "nop" ? "nop" : apuRaw === "sdl" ? "sdl" : "any";
  const usingCoreAudio = output === "any";
  const dialogueRaw = String(state.cvars.audio_dialogue_enhance?.value ?? "off").toLowerCase();
  const dialogueCurrent =
    dialogueRaw === "low" || dialogueRaw === "medium" || dialogueRaw === "high"
      ? dialogueRaw
      : "off";
  const dialogueOptions: Option[] = [
    { value: "off", label: t("common.off"), short: t("common.off"), recommended: true },
    { value: "low", label: t("audio.dialogue.low"), short: t("audio.dialogue.low") },
    { value: "medium", label: t("audio.dialogue.medium"), short: t("audio.dialogue.medium") },
    { value: "high", label: t("audio.dialogue.high"), short: t("audio.dialogue.high") }
  ];
  const dialogueRowValue =
    dialogueOptions.find((o) => o.value === dialogueCurrent)?.short ?? t("common.off");
  const outputDevRaw = String(state.cvars.audio_output_device?.value ?? "default");
  const outputDevLower = outputDevRaw.toLowerCase();
  const outputDevCurrent =
    outputDevLower === "" || outputDevLower === "default" ? "default" : outputDevRaw;
  const outputDevOptions: Option[] = [
    { value: "default", label: t("audio.microphone.default"), short: t("audio.microphone.default"), recommended: true },
    ...state.audioOutputs.map((d) => ({ value: d.name, label: d.name, short: d.name }))
  ];
  if (
    outputDevCurrent !== "default" &&
    !state.audioOutputs.some((d) => d.name === outputDevCurrent)
  ) {
    outputDevOptions.push({ value: outputDevCurrent, label: outputDevCurrent, short: outputDevCurrent });
  }
  const defaultOutputDev = state.audioOutputs.find((d) => d.isDefault) ?? state.audioOutputs[0];
  const activeOutputDev =
    outputDevCurrent === "default"
      ? defaultOutputDev
      : (state.audioOutputs.find((d) => d.name.toLowerCase() === outputDevLower) ?? defaultOutputDev);
  const surroundRaw = String(state.cvars.audio_surround_mode?.value ?? "auto").toLowerCase();
  const surroundCurrent =
    surroundRaw === "stereo" || surroundRaw === "pcm51" || surroundRaw === "ac3"
      ? surroundRaw
      : "auto";
  const channelMapRaw = String(state.cvars.audio_channel_map?.value ?? "auto");
  const showChannelMap =
    surroundCurrent !== "stereo" &&
    surroundCurrent !== "ac3" &&
    ((activeOutputDev?.channels ?? 2) > 2 || parseChannelMap(channelMapRaw) !== null);
  const outputRowValue =
    output === "nop"
      ? t("home.gameFolders.none")
      : output === "sdl"
        ? t("audio.sdl")
        : outputDevCurrent === "default"
          ? (defaultOutputDev?.name ?? t("audio.yourMac"))
          : outputDevCurrent;

  const micRaw = String(state.cvars.mic_input_device?.value ?? "auto");
  const micLower = micRaw.toLowerCase();
  const micCurrent =
    micLower === "" || micLower === "auto"
      ? "auto"
      : micLower === "none" || micLower === "off"
        ? "none"
        : micLower === "default"
          ? "default"
          : micRaw;
  const micOptions: Option[] = [
    { value: "auto", label: t("controller.automatic"), short: t("controller.automatic"), recommended: true },
    { value: "default", label: t("audio.microphone.default"), short: t("audio.microphone.default") },
    { value: "none", label: t("common.off"), short: t("common.off") },
    ...state.audioInputs.map((d) => ({ value: d.name, label: d.name, short: d.name }))
  ];
  if (
    micCurrent !== "auto" &&
    micCurrent !== "default" &&
    micCurrent !== "none" &&
    !state.audioInputs.some((d) => d.name === micCurrent)
  ) {
    micOptions.push({ value: micCurrent, label: micCurrent, short: micCurrent });
  }
  const detectedUsbMic = state.audioInputs.find((d) => d.isUsbMic);
  const defaultInputMic = state.audioInputs.find((d) => d.isDefault) ?? state.audioInputs[0];
  const activeMicDevice =
    micCurrent === "none"
      ? undefined
      : micCurrent === "auto"
        ? detectedUsbMic
        : micCurrent === "default"
          ? defaultInputMic
          : state.audioInputs.find((d) => d.name.toLowerCase() === micLower);
  const micChannels = Math.min(activeMicDevice?.channels ?? 1, 8);
  const micChannelRaw = Number(state.cvars.mic_input_channel?.value ?? 1);
  const micChannelCurrent =
    Number.isFinite(micChannelRaw) && micChannelRaw >= 0 && micChannelRaw <= micChannels
      ? Math.trunc(micChannelRaw)
      : 1;
  const micChannelOptions: Option[] = [];
  if (micChannels > 1) {
    for (let ch = 1; ch <= micChannels; ch++) {
      micChannelOptions.push({
        value: ch,
        label: t("audio.microphone.channelNumber", { number: ch }),
        short: t("audio.microphone.channelNumber", { number: ch }),
        recommended: ch === 1
      });
    }
    micChannelOptions.push({
      value: 0,
      label: t("audio.microphone.channelMix"),
      short: t("audio.microphone.channelMix")
    });
  }
  const micRowValue =
    micCurrent === "none"
      ? t("common.off")
      : micCurrent === "auto"
        ? (detectedUsbMic?.name ?? t("controller.automatic"))
        : micCurrent === "default"
          ? (defaultInputMic?.name ?? t("audio.microphone.default"))
          : micCurrent;
  return {
    id: "audio",
    label: t("audio.tab"),
    title: t("advanced.audio"),
    tone: "blue",
    menu: [
      {
        id: "volume",
        label: t("volume.label"),
        glyph: "sound",
        value: <Value name="volume" format={(v) => t("volume.value", { percent: Number(v) })} />,
        heading: t("volume.label"),
        detail: (
          <>
            <p>{t("volume.detail")}</p>
            <Slider
              name="volume"
              title={t("volume.label")}
              min={0}
              max={100}
              step={5}
              format={(v) => t("volume.value", { percent: Math.round(v) })}
            />
          </>
        )
      },
      {
        id: "sound",
        label: t("audio.gameSound"),
        glyph: "sound",
        value: <Value name="mute" options={[{ value: false, label: t("graphics.unsetInputs.on") }, { value: true, label: t("audio.muted") }]} />,
        heading: t("audio.gameSound"),
        detail: (
          <>
            <p>{t("audio.sound.detail")}</p>
            <Toggle name="mute" title={t("audio.gameSound")} off={t("graphics.unsetInputs.on")} on={t("audio.muted")} />
          </>
        )
      },
      {
        id: "dialogue",
        label: t("audio.dialogue"),
        glyph: "sound",
        value: dialogueRowValue,
        heading: t("audio.dialogue"),
        detail: (
          <>
            <p>{t("audio.dialogue.detail")}</p>
            <Options
              name="audio_dialogue_enhance"
              title={t("audio.dialogue")}
              options={dialogueOptions}
              current={dialogueCurrent}
            />
            {!usingCoreAudio ? <Aside>{t("audio.dialogue.coreaudioOnly")}</Aside> : null}
          </>
        )
      },
      {
        id: "output",
        label: t("audio.output"),
        glyph: "plug",
        value: outputRowValue,
        heading: t("audio.output"),
        detail: (
          <>
            <p>{t("audio.output.detail")}</p>
            <Options name="apu" title={t("audio.output")} options={OUTPUTS} current={output} />
            {output === "sdl" ? <Aside>{t("audio.output.sdlNote")}</Aside> : null}
            {usingCoreAudio ? (
              <>
                <p className="pref-group">{t("audio.output.device")}</p>
                <Options
                  name="audio_output_device"
                  title={t("audio.output.device")}
                  options={outputDevOptions}
                  current={outputDevCurrent}
                />
                <OutputDeviceStatus current={outputDevCurrent} state={state} />
                <p className="pref-group">{t("audio.surround")}</p>
                <Options
                  name="audio_surround_mode"
                  title={t("audio.surround")}
                  options={SURROUND_MODES}
                  current={surroundCurrent}
                />
                <SurroundStatus mode={surroundCurrent} device={activeOutputDev} />
                {showChannelMap ? (
                  <ChannelMapControls
                    raw={channelMapRaw}
                    device={activeOutputDev}
                    activeSpeaker={state.speakerTest?.running ? state.speakerTest.channel : -1}
                  />
                ) : null}
                <SpeakerTestControl speakerTest={state.speakerTest} surroundMode={surroundCurrent} />
              </>
            ) : null}
            <NextLaunchNote names={["apu"]} />
          </>
        )
      },
      {
        id: "microphone",
        label: t("audio.microphone"),
        glyph: "mic",
        value: micRowValue,
        heading: t("audio.microphone"),
        detail: (
          <>
            <p>{t("audio.microphone.detail")}</p>
            <Options
              name="mic_input_device"
              title={t("audio.microphone")}
              options={micOptions}
              current={micCurrent}
            />
            <NextLaunchNote names={["mic_input_device"]} />
            {micChannels > 1 ? (
              <>
                <p className="pref-group">{t("audio.microphone.channel")}</p>
                <Options
                  name="mic_input_channel"
                  title={t("audio.microphone.channel")}
                  options={micChannelOptions}
                  current={micChannelCurrent}
                />
              </>
            ) : null}
            <MicrophoneStatus current={micCurrent} state={state} />
          </>
        )
      },
      {
        id: "latency",
        label: t("audio.latency"),
        glyph: "clock",
        value: <Value name="apu_max_queued_frames" format={(v) => t("audio.frames", { count: Number(v) })} />,
        heading: t("audio.latency.heading"),
        detail: (
          <>
            <p>{t("audio.latency.detail")}</p>
            <Slider
              name="apu_max_queued_frames"
              title={t("audio.latency.heading")}
              min={4}
              max={64}
              step={1}
              format={(v) => `${Math.round(v)}`}
            />
            <NextLaunchNote names={["apu_max_queued_frames"]} />
          </>
        )
      },
      {
        id: "decoder",
        label: t("audio.decoder"),
        glyph: "chip",
        value: <Value name="xma_decoder" options={DECODERS} />,
        heading: t("audio.decoder"),
        detail: (
          <>
            <p>{t("audio.decoder.detail")}</p>
            <Options name="xma_decoder" title={t("audio.decoder")} options={DECODERS} />
            <p className="pref-group">{t("audio.decodeOnItsOwnThread")}</p>
            <Toggle name="use_dedicated_xma_thread" title={t("audio.decodeOnItsOwnThread")} />
            <Aside>{t("audio.decoder.threadNote")}</Aside>
            <NextLaunchNote names={["xma_decoder", "use_dedicated_xma_thread"]} />
          </>
        )
      },
      {
        id: "music",
        label: t("audio.musicPlayer"),
        glyph: "play",
        value: <Value name="enable_xmp" />,
        heading: t("audio.musicPlayer"),
        detail: (
          <>
            <p>{t("audio.music.detail")}</p>
            <Toggle name="enable_xmp" title={t("audio.musicPlayer")} />
            <NextLaunchNote names={["enable_xmp"]} />
            <MusicPlayerControls />
          </>
        )
      }
    ]
  };
}
