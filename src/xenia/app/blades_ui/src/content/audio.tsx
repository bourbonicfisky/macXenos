import type { BladeDef } from "../ui/blade";
import { send, useNative, type NativeState } from "../native";
import { NextLaunchNote, Options, Slider, Toggle, Value, type Option } from "../ui/settings-controls";
import { Aside } from "./parts";
import { t } from "../i18n";

// "any" plays through SDL on a Mac, so it reads as the Mac's output.
const OUTPUTS: Option[] = [
  { value: "sdl", get label() { return t("audio.yourMac"); }, get short() { return t("audio.yourMac"); }, recommended: true },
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
  const output = String(state.cvars.apu?.value ?? "any") === "nop" ? "nop" : "sdl";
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
  const outputRowValue =
    output === "nop"
      ? t("home.gameFolders.none")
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
        id: "output",
        label: t("audio.output"),
        glyph: "plug",
        value: outputRowValue,
        heading: t("audio.output"),
        detail: (
          <>
            <p>{t("audio.output.detail")}</p>
            <Options name="apu" title={t("audio.output")} options={OUTPUTS} current={output} />
            {output !== "nop" ? (
              <>
                <p className="pref-group">{t("audio.output.device")}</p>
                <Options
                  name="audio_output_device"
                  title={t("audio.output.device")}
                  options={outputDevOptions}
                  current={outputDevCurrent}
                />
                <OutputDeviceStatus current={outputDevCurrent} state={state} />
              </>
            ) : null}
            <NextLaunchNote names={["apu", "audio_output_device"]} />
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
