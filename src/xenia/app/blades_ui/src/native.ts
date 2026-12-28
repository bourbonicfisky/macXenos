import { useSyncExternalStore } from "react";
import { setSystemLanguages } from "./i18n";

/* ==========================================================================
   The bridge to the emulator (blades_overlay_mac.mm / blades_model.cc).

   The app pushes its whole state as JSON through window.__xeniaReceive; the
   page posts small messages back through the "xenia" WebKit message handler.
   Everything the blades show comes from this state, and every change goes
   back as a message, so nothing here owns a setting.

   Opened in a plain browser (npm run dev), there is no app: a mock state
   stands in so the blades can be built and screenshotted on their own.
   ========================================================================== */

export type CvarType = "bool" | "int" | "uint" | "float" | "string" | "path";

/** Every config setting the emulator defines, by name: the keys of
    mock-cvars.json, which tools/gen-mock-cvars.py builds from the DEFINE_*
    macros (npm run check fails if it is out of date). A name the emulator
    doesn't have is a type error, not a row that silently shows nothing. */
export type CvarName = keyof typeof import("./mock-cvars.json");
export type CvarValue = boolean | number | string;

export type Cvar = {
  name: CvarName;
  category: string;
  type: CvarType;
  value: CvarValue;
  defaultValue: CvarValue;
  description: string;
  /** Changed since this process started, for "applies next launch". */
  changed: boolean;
};

export type Renderer = "metal" | "vulkan" | "none";

export type Controller = {
  slot: number;
  present: boolean;
  kind: string;
  name: string;
  /** Whether the controller reports vibration motors. */
  rumble: boolean;
};

export type Hotkey = {
  id: number;
  /** "A + Guide = Toggle Fullscreen": the buttons, then what they do. */
  label: string;
  enabled: boolean;
  /** Works during a game (needs controller_hotkeys); otherwise home screen. */
  inGame: boolean;
};

export type RebindOutput = { output: string; label: string; binding: string };

export type RecentTitle = {
  name: string;
  path: string;
  lastPlayed: number;
  /** The game's own icon (/title-icons/ID.png), or "" if not seen yet. */
  icon: string;
  /** The game's pictures in the theme cache (/theme-cache/…), for the games
      Home shows: from its disc a tile (420x320) and a background (1920x1080),
      or downloaded a background and the box front (219x300). */
  art?: { tile?: string; back?: string; box?: string };
  /** The first signed-in player's progress in it, when they have played it. */
  achievements?: { unlocked: number; total: number; score: number; maxScore: number };
  /** Which disc of a multi-disc game this is; 0 (or absent) for one disc. */
  disc?: number;
  /** 8-hex-digit title ID when known. */
  titleId?: string;
  /** Count of installed DLC packages (00000002) for this title. */
  dlcCount?: number;
  /** Count of installed Title Updates (000B0000) for this title. */
  updateCount?: number;
};

export type InstalledContentKind = "dlc" | "update";

export type InstalledContentItem = {
  xuid: string;
  titleId: string;
  titleName: string;
  icon: string;
  kind: InstalledContentKind;
  contentType: string;
  fileName: string;
  name: string;
  bytes: number;
  path: string;
};

export type AchievementItem = {
  id: number;
  name: string;
  description: string;
  unachieved: string;
  gamerscore: number;
  unlocked: boolean;
  unlockedOnline: boolean;
  secret: boolean;
  unlockTime: number;
  icon: string;
};

export type AchievementTitle = {
  titleId: string;
  name: string;
  icon: string;
  xuid: string;
  gamertag: string;
  unlocked: number;
  total: number;
  score: number;
  maxScore: number;
  lastPlayed: number;
  items: AchievementItem[];
};

/** The folders the app looks in for games (game_library.h). */
export type GameFolders = {
  folders: string[];
  /** A scan is running; the list fills in when it ends. */
  scanning: boolean;
  /** While it runs: games found so far, and how many of `total` it has read
      (`total` is 0 until it has listed every folder). */
  found: number;
  checked: number;
  total: number;
};

export type MusicPlayer = {
  /** The player is on (enable_xmp) and exists. */
  available: boolean;
  state: "idle" | "playing" | "paused";
  volume: number;
};

export type AudioOutput = {
  name: string;
  isDefault: boolean;
  channels?: number;
  isSurround?: boolean;
  supportsPassthrough?: boolean;
  channelNames?: string[];
};

export type AudioInput = {
  name: string;
  channels: number;
  isDefault: boolean;
  isUsbMic: boolean;
};

export type KinectStatus = {
  /** Whether the Xbox 360 Kinect camera (045e:02ae) is present over USB. */
  connected: boolean;
  /** Whether the Kinect USB audio array (045e:02ad) is present. */
  audioPresent: boolean;
  /** Whether a standalone Model 1414 USB tilt motor (045e:02b0) is present. */
  motorPresent: boolean;
  /** "1414", "1473", or "" when no Kinect hardware is detected. */
  model: string;
};

export type Profile = {
  /** 16 hex digits; too wide for a JavaScript number. */
  xuid: string;
  gamertag: string;
  /** The player slot it is signed in to, or -1. */
  slot: number;
  /** Its gamer picture (64x64, /content/...), or "" for none yet. */
  picture: string;
  /** Its gamercard numbers: counted while it is signed in, remembered after.
      Missing for a profile not signed in since they were first kept. */
  stats?: { games: number; gamerscore: number; achievements: number };
};

export type ConsoleOption = { value: number; label: string };

export type ConsoleField = {
  id: string;
  label: string;
  type: "choice" | "bool" | "float" | "text";
  value: number | boolean | string;
  options?: ConsoleOption[];
  /** Read-only (shown, never edited), e.g. the console's network identity. */
  readOnly?: boolean;
};

/** The dashboard's sounds: not shipped, downloaded on request from a
    community pack (dashboard_sounds_mac.h), which the page credits. */
/** App updates (updater_mac.h). */
export type Updater = {
  /** This copy can update itself: a release bundle carrying Sparkle. False
      for a development build. */
  available: boolean;
  /** The first-launch question about update checks has been answered. */
  asked: boolean;
};

/** First-launch macOS Local Network privacy prompt for System Link. */
export type LocalNetworkPrompt = {
  available: boolean;
  asked: boolean;
};

export type DashSounds = {
  status: "missing" | "downloading" | "ready" | "failed" | "unavailable";
  /** Why the last download failed. */
  error: string;
  /** The first-run offer has been answered, either way. */
  asked: boolean;
  pack?: string;
  author?: string;
  site?: string;
};

/** The Xbox 360 gamer pictures (gamer_pictures_mac.h): a one-time download
    on request from the Internet Archive, not shipped. */
export type GamerPictures = {
  status: "missing" | "downloading" | "installing" | "ready" | "failed" | "unavailable";
  error: string;
  /** Installed pictures and the titles they come from (when ready). */
  pictures: number;
  titles: number;
  /** What the installed pictures take on disk. */
  bytes: number;
  /** Bytes so far and in all, while downloading; `total` is the size before. */
  received: number;
  total: number;
  collection?: string;
  site?: string;
};

export type TextureCacheEntry = {
  titleFolder: string;
  titleName: string;
  titleId: string;
  /** The upscaler's folder, or "dumps" or "captures" (exported originals). */
  filter: string;
  /** An AI model's own name, when it is one macXenos installs. */
  label?: string;
  /** Made by an upscaler, so it can be made again. */
  generated?: boolean;
  /** The storage limit leaves it alone. */
  keep?: boolean;
  /** Seconds since 1970. */
  lastUsed?: number;
  bytes: number;
  fileCount: number;
};

export type StoragePaths = {
  storage_root: string;
  content_root: string;
  cache_root: string;
  save_root: string;
  install_root: string;
};

export type NativeState = {
  /** False until the app has answered "ready"; the mock is always true. */
  connected: boolean;
  renderer: Renderer;
  /** The renderer the `gpu` setting picks for the next launch. */
  selectedRenderer: Renderer;
  titleOpen: boolean;
  titleName: string;
  titleId: string;
  /** Upscalers the running presenter offers (MetalFX is Metal-only). */
  upscalers: string[];
  metal4Supported?: boolean;
  /** Every setting the app reports; a few may be missing (another
      platform's), so look them up rather than assume them. */
  cvars: { [K in CvarName]?: Cvar };
  controllers: Controller[];
  hotkeys: Hotkey[];
  rebind: {
    slot: number;
    name: string;
    capturing: string;
    outputs: RebindOutput[];
  };
  console: {
    /** The console settings can't change under a running game. */
    editable: boolean;
    fields: ConsoleField[];
  };
  textureJob?: {
    running: boolean;
    available: boolean;
    state: string;
    message: string;
    completed: number;
    total: number;
    phase?: string;
    eta_seconds?: number | null;
    effectivePath?: string;
    cacheBytes?: number;
    /** Free space on the disk the textures are on. */
    freeBytes?: number;
    /** The `filter` the upscaler in use saves to; "" with upscaling off. */
    currentSet?: string;
    /** Whether new textures are saved, or why not. */
    saving?: "on" | "limit" | "disk";
    hasInstalledModel?: boolean;
    models?: Array<{
      id: string;
      name: string;
      description: string;
      license: string;
      sizeBytes: number;
      recommended: boolean;
      prescanHq?: boolean;
      installed: boolean;
      active: boolean;
      path: string;
    }>;
    installedPacks?: string[];
    cacheEntries?: TextureCacheEntry[];
  };
  timeScalar: number;
  recentTitles: RecentTitle[];
  /** Every game in the game folders and every game played here, once each,
      in no particular order (All Games sorts them). Never played: 0. */
  allGames: RecentTitle[];
  /** Installed DLC (00000002) and Title Updates (000B0000) under content_root. */
  installedContent: InstalledContentItem[];
  /** Per-title achievement lists for signed-in profiles. */
  achievementTitles: AchievementTitle[];
  gameFolders: GameFolders;
  musicPlayer: MusicPlayer;
  audioOutputs: AudioOutput[];
  audioInputs: AudioInput[];
  speakerTest?: {
    running: boolean;
    channel: number;
    mode?: "" | "stereo" | "pcm51" | "ac3" | "failed";
    requestedAc3?: boolean;
  };
  kinect: KinectStatus;
  profiles: Profile[];
  dashSounds: DashSounds;
  gamerPictures: GamerPictures;
  /** The Mac's preferred languages, most preferred first (BCP 47); empty
      off macOS. The dashboard's "Same as my Mac" picks from these. */
  systemLanguages: string[];
  /** This Mac: its chip ("Apple M4 Max"; empty when not known) and whether Low
      Power Mode is on. Animated themes are held to what it can carry. */
  mac: { chip: string; lowPower: boolean };
  /** The version, "1.0" (or "1.0+3" for a development build), for the
      Dashboard blade. */
  appVersion: string;
  /** The build: "commit (date)" for a release, "branch@commit (date)" for
      a development build. */
  appBuild: string;
  updater: Updater;
  localNetwork: LocalNetworkPrompt;
  storagePaths: StoragePaths;
};

export type NativeMessage =
  | { op: "ready" }
  | { op: "set"; name: CvarName; value: CvarValue }
  | { op: "reset"; name: CvarName }
  | { op: "resetAll" }
  | { op: "console"; id: string; value: number | boolean | string }
  | { op: "consoleReset" }
  | { op: "hotkey"; id: number; enabled: boolean }
  | { op: "assign"; from: number; to: number }
  | { op: "rebind"; output: string }
  | { op: "rebindCancel" }
  | { op: "rebindReset" }
  | { op: "action"; id: string; value?: number }
  | { op: "sound"; file: string; gain: number; rate?: number; system?: boolean }
  | { op: "dashSounds"; action: "download" | "decline" }
  | { op: "speakerTest"; action: "start" | "stop" }
  | { op: "updateOffer"; schedule: "launch" | "weekly" | "monthly" | "never" }
  | { op: "localNetworkOffer"; allow: boolean }
  | { op: "textureDumpOnly" | "textureDumpScale" | "textureScan" | "texturePrepare" | "textureScanGame" | "textureScanOnly" | "textureCancel" | "textureReveal" | "textureImportPack" }
  | { op: "textureKeep"; titleFolder: string; filter: string; keep: boolean }
  | { op: "textureInstallModel" | "textureSelectModel" | "textureRemoveModel"; modelId: string }
  | { op: "textureDeleteCacheEntries"; entries: Array<{ titleFolder: string; filter: string }> }
  | { op: "gamerPicturesDownload" }
  | { op: "gamerPicturesReveal" }
  | { op: "gamerPicturesDelete" }
  | { op: "gameArtClear" }
  | { op: "profilePicture"; xuid: string; picture: string }
  | { op: "gameFolderAdd" }
  | { op: "pickFolder"; name: CvarName; title: string }
  | { op: "revealFolder"; name: CvarName }
  | { op: "gameFolderRemove"; path: string }
  | { op: "gameFoldersRescan" }
  | { op: "launch"; path: string }
  | { op: "openGame" }
  | { op: "installContent" }
  | { op: "installedContentReveal"; xuid: string; titleId: string; contentType: string; fileName: string }
  | { op: "installedContentDelete"; xuid: string; titleId: string; contentType: string; fileName: string }
  | { op: "installedContentRefresh" }
  | { op: "stopGame" }
  | { op: "music"; id: "pause" | "resume" | "next" | "previous" | "volume"; value?: number }
  | { op: "profileCreate"; gamertag: string }
  | { op: "profileSignIn"; xuid: string; slot: number }
  | { op: "profileSignOut"; xuid: string }
  | { op: "profileRename"; xuid: string; gamertag: string }
  | { op: "profileDelete"; xuid: string }
  | { op: "profileFolder"; xuid: string }
  | { op: "close" };

type WebKitHandler = { postMessage(message: unknown): void };

function handler(): WebKitHandler | null {
  const webkit = (window as unknown as {
    webkit?: { messageHandlers?: { xenia?: WebKitHandler } };
  }).webkit;
  return webkit?.messageHandlers?.xenia ?? null;
}

/** True inside the app; false in a browser on the mock. */
export const inApp = () => handler() !== null;

let state: NativeState = emptyState();
const listeners = new Set<() => void>();

function emit() {
  for (const listener of listeners) listener();
}

/** The app's state and this page's NativeState are written by hand on both
    sides (blades_model.cc, above). A field one side renamed shows up here,
    once, as a "Blades page:" line in the app's log rather than as a blank
    row nobody notices. */
let contractChecked = false;
function checkContract(received: Record<string, unknown>) {
  if (contractChecked) return;
  contractChecked = true;
  const expected = Object.keys(emptyState()).filter((key) => key !== "connected");
  const missing = expected.filter((key) => !(key in received));
  const unknown = Object.keys(received).filter((key) => key !== "textureJob" && !expected.includes(key));
  if (missing.length || unknown.length) {
    console.error(
      `state from the app does not match NativeState: missing ${missing.join(", ") || "none"}; unknown ${unknown.join(", ") || "none"}`
    );
  }
}

/** The app calls this with its whole state, as JSON. */
(window as unknown as { __xeniaReceive: (json: string) => void }).__xeniaReceive = (
  json: string
) => {
  try {
    const received = JSON.parse(json) as Record<string, unknown>;
    checkContract(received);
    state = { ...received, connected: true } as NativeState;
    setSystemLanguages(state.systemLanguages ?? []);
    emit();
  } catch (error) {
    console.error("xenia state", error);
  }
};

/** The app calls this each time it shows the dashboard. */
export const SHOWN_EVENT = "xenia-shown";
(window as unknown as { __xeniaShown: () => void }).__xeniaShown = () => {
  window.dispatchEvent(new CustomEvent(SHOWN_EVENT));
};

export function send(message: NativeMessage) {
  const native = handler();
  if (native) {
    native.postMessage(message);
    return;
  }
  // Outside the app only the dev server has a stand-in; a shipped page with
  // no app behind it has nothing to talk to.
  if (!import.meta.env.DEV) return;
  void import("./mock").then(({ mockApply }) => {
    state = mockApply(state, message);
    emit();
  });
}

let started = false;
function start() {
  if (started) return;
  started = true;
  if (handler()) {
    send({ op: "ready" });
  } else if (import.meta.env.DEV) {
    void import("./mock").then(({ mockState }) => {
      state = mockState();
      emit();
    });
  }
}

function subscribe(listener: () => void) {
  start();
  listeners.add(listener);
  return () => listeners.delete(listener);
}

export function useNative(): NativeState {
  return useSyncExternalStore(subscribe, () => state, () => state);
}

export function getNative(): NativeState {
  return state;
}

/** Sets a setting right away in the page (so the UI answers at once) and
    tells the app, which applies and saves it and pushes the new state. */
export function setCvar(name: CvarName, value: CvarValue) {
  const cvar = state.cvars[name];
  if (cvar) {
    state = {
      ...state,
      cvars: { ...state.cvars, [name]: { ...cvar, value, changed: true } }
    };
    emit();
  }
  send({ op: "set", name, value });
}

function emptyState(): NativeState {
  return {
    connected: false,
    renderer: "none",
    selectedRenderer: "none",
    titleOpen: false,
    titleName: "",
    titleId: "",
    upscalers: ["bilinear", "cas", "fsr"],
    metal4Supported: false,
    cvars: {},
    controllers: [],
    hotkeys: [],
    rebind: { slot: -1, name: "", capturing: "", outputs: [] },
    console: { editable: true, fields: [] },
    timeScalar: 1,
    recentTitles: [],
    allGames: [],
    installedContent: [],
    achievementTitles: [],
    gameFolders: { folders: [], scanning: false, found: 0, checked: 0, total: 0 },
    musicPlayer: { available: false, state: "idle", volume: 1 },
    audioOutputs: [],
    audioInputs: [],
    speakerTest: { running: false, channel: -1, mode: "", requestedAc3: false },
    kinect: { connected: false, audioPresent: false, motorPresent: false, model: "" },
    profiles: [],
    dashSounds: { status: "unavailable", error: "", asked: true },
    gamerPictures: { status: "unavailable", error: "", pictures: 0, titles: 0, bytes: 0, received: 0, total: 0 },
    systemLanguages: [],
    mac: { chip: "", lowPower: false },
    appVersion: "",
    appBuild: "",
    updater: { available: false, asked: true },
    localNetwork: { available: false, asked: true },
    storagePaths: {
      storage_root: "",
      content_root: "",
      cache_root: "",
      save_root: "",
      install_root: ""
    }
  };
}
