import { useEffect, useState } from "react";
import type { BladeDef } from "../ui/blade";
import { inApp, send, setCvar, useNative, type NativeState } from "../native";
import {
  NextLaunchNote,
  Options,
  Slider,
  Toggle,
  Value,
  announceSetting,
  useCvar,
  type Option
} from "../ui/settings-controls";
import { Aside, PaneAction } from "./parts";
import { ControllerMap } from "../ui/controller-map";
import { formatPercent, t, type MessageKey } from "../i18n";

const players = () => [1, 2, 3, 4].map((player) => t("controller.player", { player }));

const KEYBOARD_MODES: Option[] = [
  { value: 0, get label() { return t("graphics.qos.off"); }, get short() { return t("graphics.qos.off"); } },
  { value: 1, get label() { return t("controller.playsAsAController"); }, get short() { return t("controller.title"); } },
  { value: 2, get label() { return t("controller.passthrough"); }, get short() { return t("controller.passthrough"); } }
];

const keyboardPlayers = (): Option[] => players().map((label, value) => ({ value, label, short: label }));

const DASHBOARD_KEYS: Option[] = [
  { value: "F6", label: "F6", short: "F6", recommended: true },
  { value: "F7", label: "F7", short: "F7" },
  { value: "F8", label: "F8", short: "F8" },
  { value: "F10", label: "F10", short: "F10" },
  { value: "none", get label() { return t("home.gameFolders.none"); }, get short() { return t("home.gameFolders.none"); } }
];

const DASHBOARD_BUTTONS: Option[] = [
  { value: "guide", get label() { return t("controller.tapGuide"); }, short: "Guide", recommended: true },
  { value: "back_start", label: "Back + Start", short: "Back + Start" },
  { value: "none", get label() { return t("home.gameFolders.none"); }, get short() { return t("home.gameFolders.none"); } }
];

const INPUT_SYSTEMS: Option[] = [
  { value: "any", get label() { return t("controller.automatic"); }, get short() { return t("controller.automatic"); } },
  { value: "sdl", get label() { return t("controller.gameControllersSDL"); }, short: "SDL" },
  { value: "keyboard", get label() { return t("controller.keyboardOnly"); }, get short() { return t("controller.keyboard"); } },
  { value: "nop", get label() { return t("home.gameFolders.none"); }, get short() { return t("home.gameFolders.none"); } }
];

const KINECT_MODES: Option[] = [
  { value: "auto", get label() { return t("controller.automatic"); }, get short() { return t("controller.automatic"); }, recommended: true },
  { value: "on", get label() { return t("common.on"); }, get short() { return t("common.on"); } },
  { value: "off", get label() { return t("common.off"); }, get short() { return t("common.off"); } }
];

const KINECT_MICROPHONES: Option[] = [
  { value: "auto", get label() { return t("controller.automatic"); }, get short() { return t("controller.automatic"); }, recommended: true },
  { value: "kinect", get label() { return t("controller.kinect.micKinect"); }, get short() { return t("controller.kinect.micKinect"); } },
  { value: "host", get label() { return t("controller.kinect.micHost"); }, get short() { return t("controller.kinect.micHost"); } },
  { value: "off", get label() { return t("common.off"); }, get short() { return t("common.off"); } }
];

const percent = (value: number) => formatPercent(value);

// Anti-dead zone presets: off, a mild one, and the console's own dead zones
// for the left stick (7849 of 32767) and the right (8689), which most games
// use as they are.
const ANTI_DEADZONE_PRESETS = [0, 0.15, 0.24, 0.27];

/** One stick's anti-dead zone: the presets, or a slider for any other value. */
function AntiDeadzone({
  name,
  title
}: {
  name: "left_stick_anti_deadzone_percentage" | "right_stick_anti_deadzone_percentage";
  title: string;
}) {
  const value = Number(useCvar(name)?.value ?? 0);
  const preset = ANTI_DEADZONE_PRESETS.find((p) => Math.abs(p - value) < 0.0005);
  // -1 stands for Custom.
  const choice = preset ?? -1;
  return (
    <>
      <Options
        name={name}
        title={title}
        options={[
          ...ANTI_DEADZONE_PRESETS.map((p) => ({ value: p, label: p === 0 ? t("controller.antiDeadzone.off") : percent(p) })),
          { value: -1, label: t("controller.antiDeadzone.custom") }
        ]}
        current={choice}
        onChoose={(chosen) => {
          const picked = Number(chosen);
          if (picked >= 0) setCvar(name, picked);
          // Custom keeps a value already off the presets; otherwise it
          // starts between the mild preset and the console's.
          else if (preset !== undefined) setCvar(name, 0.2);
        }}
      />
      {choice === -1 ? <Slider name={name} title={title} min={0.01} max={0.5} step={0.01} format={percent} /> : null}
    </>
  );
}

/** Each pad that is plugged in, and which player it plays as. */
function Controllers() {
  const { controllers } = useNative();
  const present = controllers.filter((c) => c.present);
  if (present.length === 0) {
    return <p className="pad-status m-0">{t("controller.noneConnected")}</p>;
  }
  return (
    <>
      {present.map((controller) => (
        <div key={controller.slot} className="grid gap-[0.2em]">
          <p className="pref-group m-0">
            {controller.name || t("controller.title")}{" "}
            <span className="pad-status font-normal">({controller.kind})</span>
          </p>
          <div
            role="radiogroup"
            aria-label={t("controller.playsAs", { name: controller.name })}
            className="flex flex-wrap gap-[0.5em]"
          >
            {players().map((label, slot) => (
              <button
                key={slot}
                type="button"
                role="radio"
                aria-checked={controller.slot === slot}
                className="pref-option rounded-row inline-flex min-h-[2.2em] cursor-pointer items-center px-[0.85em]"
                onClick={() => {
                  if (controller.slot === slot) return;
                  send({ op: "assign", from: controller.slot, to: slot });
                  announceSetting(controller.name || t("controller.title"), label);
                }}
              >
                {label}
              </button>
            ))}
          </div>
        </div>
      ))}
    </>
  );
}

/** Button remapping for the first connected pad, on a drawing of it. */
function Remap() {
  return (
    <>
      <ControllerMap />
      <PaneAction
        onSelect={() => {
          send({ op: "rebindReset" });
          announceSetting(t("controller.map.title"), t("controller.map.default"));
        }}
      >
        {t("controller.map.reset")}
      </PaneAction>
    </>
  );
}

/* The controller hotkeys, as a chart: the buttons to press, drawn as the
   pad's own, what they do, and Off / On. */

const BUTTONS: Record<string, { text: string; className: string; name: string }> = {
  Guide: { text: "", className: "pad-chip pad-chip--guide", name: "Guide" },
  A: { text: "A", className: "pad-key pad-key--a", name: "A" },
  B: { text: "B", className: "pad-key pad-key--b", name: "B" },
  X: { text: "X", className: "pad-key pad-key--x", name: "X" },
  Y: { text: "Y", className: "pad-key pad-key--y", name: "Y" },
  "Left Shoulder": { text: "LB", className: "pad-chip", get name() { return t("controller.leftBumper"); } },
  "Right Shoulder": { text: "RB", className: "pad-chip", get name() { return t("controller.rightBumper"); } },
  Start: { text: "Start", className: "pad-chip", name: "Start" },
  Back: { text: "Back", className: "pad-chip", name: "Back" },
  "D-PAD Up": { text: "↑", className: "pad-chip", get name() { return t("controller.dpadUp"); } },
  "D-PAD Down": { text: "↓", className: "pad-chip", get name() { return t("controller.dpadDown"); } },
  "D-PAD Left": { text: "←", className: "pad-chip", get name() { return t("controller.dpadLeft"); } },
  "D-PAD Right": { text: "→", className: "pad-chip", get name() { return t("controller.dpadRight"); } }
};

// The app's own wording, in plain words.
const ACTIONS: Record<string, MessageKey> = {
  "Toggle Fullscreen": "controller.action.fullscreen",
  "Clear GPU Cache": "controller.action.clearCache",
  "Toggle Controller Vibration": "controller.action.vibration",
  "Half CPU Scalar": "controller.action.halfSpeed",
  "Double CPU Scalar": "controller.action.doubleSpeed",
  "Reset CPU Scalar": "controller.action.normalSpeed",
  "Toggle Readback Resolve": "controller.action.readback",
  "Toggle Clear Memory Page State": "controller.action.memoryPages",
  "Run Selected Title": "controller.action.play",
  "Title Selection +1": "controller.action.next",
  "Title Selection -1": "controller.action.previous"
};

function parseHotkey(label: string) {
  const [combo, ...rest] = label.split(" = ");
  let action = rest.join(" = ").trim();
  const vulkanOnly = /\(Vulkan only\)/.test(action);
  action = action.replace(/\s*\(Vulkan only\)/, "").trim();
  if (/loglevel/i.test(action)) action = t("controller.action.logging");
  const buttons = combo
    .split(" + ")
    .map((b) => b.trim())
    // Guide is held first, so it leads.
    .sort((a, b) => (a === "Guide" ? -1 : b === "Guide" ? 1 : 0));
  return { buttons, action: ACTIONS[action] ? t(ACTIONS[action]) : action, vulkanOnly };
}

function HotkeyChart({ inGame }: { inGame: boolean }) {
  const state = useNative();
  const listening = state.cvars.controller_hotkeys?.value === true;
  const hotkeys = state.hotkeys
    .filter((h) => h.inGame === inGame)
    .map((h) => ({ ...h, ...parseHotkey(h.label) }))
    .filter((h) => !h.vulkanOnly);
  return (
    <div className="grid">
      {inGame && !listening ? (
        <p className="menu-note m-0 text-[0.78em]">{t("controller.hotkeys.disabled")}</p>
      ) : null}
      {hotkeys.map((hotkey) => {
        const off = !hotkey.enabled || (inGame && !listening);
        return (
          <div
            key={hotkey.id}
            className="hotkey-row flex items-center gap-[0.7em]"
            data-off={off || undefined}
          >
            <span className="hotkey-combo inline-flex shrink-0 items-center gap-[0.25em]">
              {hotkey.buttons.map((button, i) => {
                const shape = BUTTONS[button] ?? { text: button, className: "pad-chip", name: button };
                return (
                  <span key={button} className="inline-flex items-center gap-[0.25em]">
                    {i > 0 ? <span aria-hidden="true">+</span> : null}
                    <span className={shape.className} title={shape.name} aria-label={shape.name}>
                      {shape.text}
                    </span>
                  </span>
                );
              })}
            </span>
            <span className="hotkey-action min-w-0 flex-1">
              {hotkey.action}
            </span>
            <button
              type="button"
              role="switch"
              aria-checked={hotkey.enabled}
              aria-label={hotkey.action}
              className="pref-switch shrink-0 cursor-pointer"
              onClick={() => {
                send({ op: "hotkey", id: hotkey.id, enabled: !hotkey.enabled });
                announceSetting(hotkey.action, hotkey.enabled ? t("common.off") : t("common.on"));
              }}
            >
              <span className="pref-switch-knob" aria-hidden="true" />
            </button>
          </div>
        );
      })}
    </div>
  );
}

function ConnectedValue() {
  const { controllers } = useNative();
  const count = controllers.filter((c) => c.present).length;
  return <>{count === 0 ? t("home.gameFolders.none") : t("controller.connected", { count })}</>;
}

function resolveKinectMode(state: NativeState): "auto" | "on" | "off" {
  const modeRaw = String(state.cvars.kinect_mode?.value ?? "auto").toLowerCase();
  if (modeRaw === "off" || modeRaw === "false" || modeRaw === "0") return "off";
  if (modeRaw === "on" || modeRaw === "true" || modeRaw === "1") return "on";
  if (state.cvars.allow_nui_initialization?.value === true) return "on";
  return "auto";
}

function KinectRowValue() {
  const state = useNative();
  const mode = resolveKinectMode(state);
  if (mode === "off") return <>{t("common.off")}</>;
  const active = mode === "on" || state.kinect.connected;
  if (active && state.kinect.connected && state.kinect.model) {
    return <>{t("controller.kinect.model", { model: state.kinect.model })}</>;
  }
  if (mode === "on") return <>{t("common.on")}</>;
  return <>{t("controller.automatic")}</>;
}

function KinectPreviewBox({ connected, titleOpen, alt }: { connected: boolean; titleOpen: boolean; alt: string }) {
  const [tick, setTick] = useState(0);
  const [hasFrame, setHasFrame] = useState(false);

  useEffect(() => {
    if (!inApp() || !connected) return;
    if (!titleOpen) {
      send({ op: "action", id: "kinectPreviewStart" });
    }
    const timer = window.setInterval(() => setTick((n) => n + 1), 120);
    return () => {
      window.clearInterval(timer);
      if (!titleOpen) {
        send({ op: "action", id: "kinectPreviewStop" });
      }
    };
  }, [connected, titleOpen]);

  if (!inApp() || !connected) return null;

  return (
    <div className="mt-[0.5em] overflow-hidden rounded-[6px] border border-white/15 bg-black/50">
      <img
        src={`/kinect-preview.bmp?t=${tick}`}
        alt={alt}
        className="block w-full max-h-[18em] object-contain"
        style={{ opacity: hasFrame ? 1 : 0.25 }}
        onLoad={() => setHasFrame(true)}
        onError={() => setHasFrame(false)}
      />
    </div>
  );
}

function KinectPane() {
  const state = useNative();
  const kinectMode = resolveKinectMode(state);
  const enabled = kinectMode === "on" || (kinectMode === "auto" && state.kinect.connected);
  const preview = state.cvars.kinect_preview?.value === true;
  const mode = state.cvars.kinect_preview_mode?.value;
  const previewMode = mode === "camera" || mode === "depth" ? mode : "both";
  const views = {
    both: t("controller.kinect.both"),
    camera: t("controller.kinect.cameraOnly"),
    depth: t("controller.kinect.depthOnly")
  };
  const micRaw = String(state.cvars.kinect_microphone?.value ?? "auto").toLowerCase();
  const micCurrent =
    micRaw === "kinect" || micRaw === "host" || micRaw === "off" ? micRaw : "auto";
  const hostMicCurrent = String(state.cvars.kinect_host_microphone?.value ?? "");
  const hostMicOptions: Option[] = [
    { value: "", label: t("audio.microphone.default"), short: t("audio.microphone.default"), recommended: true },
    ...state.audioInputs.map((d) => ({ value: d.name, label: d.name, short: d.name }))
  ];
  if (
    hostMicCurrent !== "" &&
    !state.audioInputs.some((d) => d.name === hostMicCurrent)
  ) {
    hostMicOptions.push({ value: hostMicCurrent, label: hostMicCurrent, short: hostMicCurrent });
  }
  const statusText = state.kinect.connected
    ? state.kinect.model
      ? t("controller.kinect.detected", { model: state.kinect.model })
      : t("controller.kinect.detectedGeneric")
    : t("controller.kinect.notDetected");

  return (
    <>
      <p>{t("controller.kinect.detail")}</p>
      <Aside>{statusText}</Aside>
      <Options
        name="kinect_mode"
        title={t("controller.kinect.enable")}
        options={KINECT_MODES}
        current={kinectMode}
        onChoose={(value) => {
          const picked = String(value);
          setCvar("kinect_mode", picked);
          setCvar("allow_nui_initialization", picked === "on");
        }}
      />
      {enabled ? (
        <>
          <p className="pref-group">{t("controller.kinect.preview")}</p>
          <Toggle name="kinect_preview" title={t("controller.kinect.preview")} />
          {preview ? (
            <>
              <Options
                name="kinect_preview_mode"
                title={t("native.menu.view")}
                options={Object.entries(views).map(([value, label]) => ({ value, label, short: label }))}
                current={previewMode}
              />
              <p className="pref-group">{t("controller.kinect.skeleton")}</p>
              <Toggle name="kinect_preview_skeleton" title={t("controller.kinect.skeleton")} />
              <KinectPreviewBox
                connected={state.kinect.connected}
                titleOpen={state.titleOpen}
                alt={previewMode === "both" ? t("controller.kinect.previewAlt") : views[previewMode]}
              />
            </>
          ) : null}
          <p className="pref-group">{t("controller.kinect.tilt")}</p>
          <Toggle name="kinect_tilt" title={t("controller.kinect.tilt")} />
          <PaneAction
            quiet
            disabled={!state.kinect.motorPresent || state.cvars.kinect_tilt?.value === false}
            onSelect={() => send({ op: "action", id: "testKinectTilt" })}
          >
            {t("controller.kinect.testTilt")}
          </PaneAction>
          {state.kinect.connected && !state.kinect.motorPresent ? (
            <Aside>{t("controller.kinect.tiltSimulatedNote")}</Aside>
          ) : null}
          <p className="pref-group">{t("controller.kinect.mirror")}</p>
          <Toggle name="kinect_mirror" title={t("controller.kinect.mirror")} />
          <p className="pref-group">{t("controller.kinect.microphone")}</p>
          <Options
            name="kinect_microphone"
            title={t("controller.kinect.microphone")}
            options={KINECT_MICROPHONES}
            current={micCurrent}
          />
          {micCurrent === "auto" || micCurrent === "host" ? (
            <>
              <p className="pref-group">{t("controller.kinect.micHost")}</p>
              <Options
                name="kinect_host_microphone"
                title={t("controller.kinect.micHost")}
                options={hostMicOptions}
                current={hostMicCurrent}
                dropdown={hostMicOptions.length > 4}
              />
            </>
          ) : null}
        </>
      ) : null}
      <NextLaunchNote
        names={[
          "kinect_mode",
          "allow_nui_initialization",
          "kinect_mirror",
          "kinect_microphone",
          "kinect_host_microphone"
        ]}
      />
    </>
  );
}

/** The Vibration pane: the switch, a test pulse, and a note for a connected
    controller that reports no motors (the switch does nothing for it). */
function Vibration() {
  const state = useNative();
  const enabled = state.cvars.vibration?.value !== false;
  const present = state.controllers.filter((c) => c.present);
  const silent = present.filter((c) => !c.rumble);
  const canTest = enabled && present.some((c) => c.rumble);
  return (
    <>
      <p>{t("controller.vibration.body")}</p>
      <Toggle name="vibration" title={t("controller.vibration")} />
      <PaneAction
        quiet
        disabled={!canTest}
        onSelect={() => send({ op: "action", id: "testVibration" })}
      >
        {t("controller.vibration.test")}
      </PaneAction>
      {present.length === 0 ? (
        <Aside>{t("controller.vibration.connect")}</Aside>
      ) : !enabled ? (
        <Aside>{t("controller.vibration.turnOn")}</Aside>
      ) : null}
      {silent.map((c) => (
        <Aside key={c.slot}>
          {t("controller.vibration.noMotors", { name: c.name || players()[c.slot] })}
        </Aside>
      ))}
    </>
  );
}

export function controller(_state: NativeState): BladeDef {
  return {
    id: "controller",
    label: t("controller.tab"),
    title: t("controller.title"),
    tone: "orange",
    menu: [
      {
        id: "controllers",
        label: t("controller.controllers"),
        glyph: "pad",
        value: <ConnectedValue />,
        heading: t("controller.connectedControllers"),
        detail: (
          <>
            <p>{t("controller.connected.detail")}</p>
            <Controllers />
          </>
        )
      },
      {
        id: "remap",
        label: t("controller.map.title"),
        glyph: "keys",
        heading: t("controller.map.title"),
        detail: (
          <>
            <Remap />
          </>
        )
      },
      {
        id: "vibration",
        label: t("controller.vibration"),
        glyph: "bolt",
        value: <Value name="vibration" />,
        heading: t("controller.vibration"),
        detail: <Vibration />
      },
      {
        id: "deadzones",
        label: t("controller.stickDeadZones"),
        glyph: "target",
        heading: t("controller.stickDeadZones"),
        detail: (
          <>
            <p>{t("controller.deadZones.detail")}</p>
            <p className="pref-group">{t("controller.leftStick")}</p>
            <Slider
              name="left_stick_deadzone_percentage"
              title={t("controller.leftStickDeadZone")}
              min={0}
              max={0.5}
              step={0.01}
              format={percent}
            />
            <p className="pref-group">{t("controller.rightStick")}</p>
            <Slider
              name="right_stick_deadzone_percentage"
              title={t("controller.rightStickDeadZone")}
              min={0}
              max={0.5}
              step={0.01}
              format={percent}
            />
          </>
        )
      },
      {
        id: "anti-deadzones",
        label: t("controller.antiDeadzone.label"),
        glyph: "target",
        heading: t("controller.antiDeadzone.label"),
        detail: (
          <>
            <p>{t("controller.antiDeadzone.body")}</p>
            <Aside>{t("controller.antiDeadzone.hint")}</Aside>
            <p className="pref-group">{t("controller.antiDeadzone.left")}</p>
            <AntiDeadzone
              name="left_stick_anti_deadzone_percentage"
              title={t("controller.antiDeadzone.leftTitle")}
            />
            <p className="pref-group">{t("controller.antiDeadzone.right")}</p>
            <AntiDeadzone
              name="right_stick_anti_deadzone_percentage"
              title={t("controller.antiDeadzone.rightTitle")}
            />
          </>
        )
      },
      {
        id: "guide",
        label: t("controller.guideButton"),
        glyph: "play",
        value: <Value name="guide_button" />,
        heading: t("controller.guideButton"),
        detail: (
          <>
            <p>{t("controller.guide.detail")}</p>
            <Toggle name="guide_button" title={t("controller.guideButton")} />
          </>
        )
      },
      {
        id: "hotkeys",
        label: t("controller.hotkeys"),
        glyph: "star",
        value: <Value name="controller_hotkeys" />,
        heading: t("controller.hotkeys"),
        detail: (
          <>
            <p>{t("controller.hotkeys.detail")}</p>
            <p className="pref-group">{t("controller.duringAGame")}</p>
            <Toggle name="controller_hotkeys" title={t("controller.hotkeys.inGame")} />
            <NextLaunchNote names={["controller_hotkeys"]} />
            <HotkeyChart inGame />
            <p className="pref-group">{t("controller.onTheHomeScreen")}</p>
            <HotkeyChart inGame={false} />
          </>
        )
      },
      {
        id: "dashboard-shortcut",
        label: t("controller.dashboardShortcut"),
        glyph: "keys",
        value: <Value name="preferences_button" options={DASHBOARD_BUTTONS} />,
        heading: t("controller.dashboardShortcut"),
        detail: (
          <>
            <p>{t("controller.shortcut.detail")}</p>
            <p className="pref-group">{t("controller.onAController")}</p>
            <Options name="preferences_button" title={t("controller.dashboardButton")} options={DASHBOARD_BUTTONS} />
            <Aside>{t("controller.shortcut.guideNote")}</Aside>
            <p className="pref-group">{t("controller.onTheKeyboard")}</p>
            <Options name="preferences_key" title={t("controller.dashboardKey")} options={DASHBOARD_KEYS} />
            <Aside>{t("controller.shortcut.keyboardNote")}</Aside>
          </>
        )
      },
      {
        id: "keyboard",
        label: t("controller.keyboard"),
        glyph: "keys",
        value: <Value name="keyboard_mode" options={KEYBOARD_MODES} />,
        heading: t("controller.playingOnTheKeyboard"),
        detail: (
          <>
            <p>{t("controller.keyboard.detail")}</p>
            <Options name="keyboard_mode" title={t("controller.keyboard")} options={KEYBOARD_MODES} />
            <p className="pref-group">{t("controller.keyboard.player")}</p>
            <Options name="keyboard_user_index" title={t("controller.keyboardPlayer")} options={keyboardPlayers()} />
            <NextLaunchNote names={["keyboard_mode", "keyboard_user_index"]} />
          </>
        )
      },
      {
        id: "kinect",
        label: t("controller.kinect"),
        glyph: "eye",
        value: <KinectRowValue />,
        heading: t("controller.kinect"),
        detail: <KinectPane />
      },
      {
        id: "input-system",
        label: t("controller.inputSystem"),
        glyph: "plug",
        value: <Value name="hid" options={INPUT_SYSTEMS} />,
        heading: t("controller.inputSystem"),
        detail: (
          <>
            <p>{t("controller.input.detail")}</p>
            <Options name="hid" title={t("controller.inputSystem")} options={INPUT_SYSTEMS} />
            <Aside>{t("controller.input.nextLaunch")}</Aside>
            <NextLaunchNote names={["hid"]} whenChanged />
          </>
        )
      }
    ]
  };
}
