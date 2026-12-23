import { getNative, inApp, send } from "../native";
import { getPreferences, VolumePref } from "./preferences";
import { moduleFor } from "./theme-pack";

/**
 * The Blades dashboard's sounds. They are not shipped: the app downloads a
 * community pack on request (dashboard_sounds_mac.h) and plays the files
 * natively, under the names below. Until they are there the dashboard is
 * silent. In a browser (npm run dev) they are read from public/dash-sounds,
 * if a developer copied them there; that folder is never committed.
 *
 * Web Audio rather than <audio> in the browser, so a focus tick lands on the
 * keypress instead of a beat later. Browsers keep the context suspended until
 * the first click or keypress; it resumes on that gesture.
 */

export type SoundName =
  | "switch1"
  | "switch2"
  | "switch3"
  | "switch4"
  | "switch5"
  | "switch6"
  | "switch7"
  | "focus"
  | "select"
  | "bump"
  | "toggle"
  | "open"
  | "back"
  | "notify";

// The installed files (without .wav). The pack holds a single blade-switch
// whoosh (matching Blade 2 on the Xbox 360 dashboard); we pitch-shift it up as
// you move rightward across the blades (matching macxenos.com and the original
// dashboard), and play the focus tick quieter for "nowhere further".
const FILES: Record<SoundName, string> = {
  switch1: "blade",
  switch2: "blade",
  switch3: "blade",
  switch4: "blade",
  switch5: "blade",
  switch6: "blade",
  switch7: "blade",
  focus: "focus", // the cursor moves to another row
  select: "select", // A: a row, button or option is chosen
  bump: "focus", // nowhere further to go
  toggle: "toggle", // day / night
  open: "select", // A opens a row's sub-menu
  back: "back", // B leaves it
  notify: "notify" // the "Preference saved" toast
};

// A theme can ask for the Mac's own sounds instead: nothing for moving, choosing
// or opening, only an alert when something can't be done. They are played from the player's own macOS and are never
// shipped or downloaded (playSound in blades_overlay_mac.mm has the same two).
const MAC_FILES: Partial<Record<SoundName, "Tink" | "Pop">> = { bump: "Tink", notify: "Pop" };
const macSounds = () => !!moduleFor(getPreferences().theme).macSounds;

const LEVEL: Partial<Record<SoundName, number>> = { bump: 0.45 };

// Rising playback-rate steps across the blades (~1.65 semitones per blade,
// anchored at 1.00 on blade 2 where the pack's blade.wav sits naturally).
const RATE: Partial<Record<SoundName, number>> = {
  switch1: 0.9,
  switch2: 1.0,
  switch3: 1.1,
  switch4: 1.21,
  switch5: 1.33,
  switch6: 1.46,
  switch7: 1.58
};

const SWITCHES: SoundName[] = [
  "switch1",
  "switch2",
  "switch3",
  "switch4",
  "switch5",
  "switch6",
  "switch7"
];

/** The switch sound for the blade at this position. */
export function switchSound(index: number): SoundName {
  return SWITCHES[Math.min(Math.max(index, 0), SWITCHES.length - 1)];
}

/** Playback pitch ratio for a sound (1.0 for normal pitch). */
export function soundRate(name: SoundName): number {
  return RATE[name] ?? 1;
}

export const GAIN: Record<VolumePref, number> = {
  normal: 1,
  soft: 0.55,
  softer: 0.3,
  quiet: 0.15
};

let context: AudioContext | null = null;
let output: GainNode | null = null;
let loading: Promise<void> | null = null;
// Keyed by file: several sounds share one (A presses and row moves).
const buffers = new Map<string, AudioBuffer>();

function audio(): AudioContext | null {
  if (context) return context;
  const AudioContextClass =
    window.AudioContext ??
    (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
  if (!AudioContextClass) return null;
  context = new AudioContextClass();
  output = context.createGain();
  output.connect(context.destination);
  const resume = () => {
    if (context?.state === "suspended") void context.resume();
  };
  window.addEventListener("pointerdown", resume, { capture: true });
  window.addEventListener("keydown", resume, { capture: true });
  return context;
}

export function loadSounds(): Promise<void> {
  if (loading) return loading;
  // In the app the sounds play natively (blades_overlay_mac.mm).
  if (inApp()) return Promise.resolve();
  const ctx = audio();
  if (!ctx) return Promise.resolve();
  loading = Promise.all(
    [...new Set(Object.values(FILES))].map(async (file) => {
      try {
        const response = await fetch(`/dash-sounds/${file}.wav`);
        if (!response.ok) throw new Error(`HTTP ${response.status}`);
        buffers.set(file, await ctx.decodeAudioData(await response.arrayBuffer()));
      } catch {
        // Not there: the dashboard stays silent, as in the app before the
        // download.
      }
    }).concat(Object.values(MAC_FILES).map(async (file) => {
      try {
        const response = await fetch(`/mac-sounds/${file}.wav`);
        if (response.ok) buffers.set(file, await ctx.decodeAudioData(await response.arrayBuffer()));
      } catch { /* Not a Mac: silent. */ }
    }))
  ).then(() => undefined);
  return loading;
}

export function playSound(name: SoundName) {
  const prefs = getPreferences();
  if (prefs.sound !== "on") return;
  const gain = GAIN[prefs.volume] * (LEVEL[name] ?? 1);
  const mac = macSounds();
  const file = mac ? MAC_FILES[name] : FILES[name];
  if (!file) return;
  const rate = mac ? 1 : soundRate(name);
  if (inApp()) {
    if (mac) send({ op: "sound", file, gain, system: true });
    else if (getNative().dashSounds.status === "ready") send({ op: "sound", file, gain, rate });
    return;
  }
  const ctx = audio();
  if (!ctx || !output) return;
  if (ctx.state === "suspended") void ctx.resume();
  const buffer = buffers.get(file);
  if (!buffer) {
    void loadSounds();
    return;
  }
  output.gain.value = gain;
  const source = ctx.createBufferSource();
  source.buffer = buffer;
  source.playbackRate.value = rate;
  source.connect(output);
  source.start();
}
