import { defaultPictureUrl } from "./default-pictures";
import cvars from "./mock-cvars.json";
import { keptByResetAll } from "./content/advanced";
import type { Cvar, CvarName, NativeMessage, NativeState } from "./native";

/* A stand-in for the app, for `npm run dev` in a browser. mock-cvars.json is
   every config setting with its source default (regenerate it from the
   DEFINE_* macros when settings change); the rest is a plausible console. */

export function mockState(): NativeState {
  const state: NativeState = {
    connected: true,
    renderer: "metal",
    selectedRenderer: "metal",
    titleOpen: false,
    titleName: "",
    titleId: "",
    upscalers: ["bilinear", "cas", "fsr", "metalfx", "metalfx_temporal"],
    metal4Supported: true,
    cvars: structuredClone(cvars as unknown as Record<string, Cvar>),
    controllers: [
      { slot: 0, present: true, kind: "Xbox", name: "Xbox Wireless Controller", rumble: true },
      { slot: 1, present: false, kind: "Unknown", name: "", rumble: false },
      { slot: 2, present: false, kind: "Unknown", name: "", rumble: false },
      { slot: 3, present: false, kind: "Unknown", name: "", rumble: false }
    ],
    hotkeys: [
      { id: 1, label: "Y + Guide = Toggle Fullscreen", enabled: true, inGame: true },
      { id: 2, label: "Right Shoulder + Guide = Clear GPU Cache", enabled: true, inGame: true },
      { id: 3, label: "Left Shoulder + Guide = Toggle Controller Vibration", enabled: true, inGame: true },
      { id: 4, label: "D-PAD Down + Guide = Half CPU Scalar", enabled: true, inGame: true },
      { id: 5, label: "A + Guide = Toggle Readback Resolve (Vulkan only)", enabled: true, inGame: true },
      { id: 6, label: "B + Guide = Toggle between loglevel set in config and the 'Disabled' loglevel.", enabled: false, inGame: true },
      { id: 7, label: "Start = Run Selected Title", enabled: true, inGame: false },
      { id: 8, label: "D-PAD Down = Title Selection +1", enabled: true, inGame: false },
      { id: 9, label: "D-PAD Up = Title Selection -1", enabled: true, inGame: false }
    ],
    rebind: {
      slot: 0,
      name: "Xbox Wireless Controller",
      capturing: "",
      outputs: [
        { output: "a", label: "A / Cross", binding: "b0" },
        { output: "b", label: "B / Circle", binding: "b1" },
        { output: "x", label: "X / Square", binding: "b2" },
        { output: "y", label: "Y / Triangle", binding: "b3" },
        { output: "leftshoulder", label: "Left bumper (LB / L1)", binding: "b4" },
        { output: "rightshoulder", label: "Right bumper (RB / R1)", binding: "b5" },
        { output: "lefttrigger", label: "Left trigger (LT / L2)", binding: "a2" },
        { output: "righttrigger", label: "Right trigger (RT / R2)", binding: "a5" },
        { output: "back", label: "Back / Share", binding: "b6" },
        { output: "start", label: "Start / Options", binding: "b7" },
        { output: "guide", label: "Guide / Home", binding: "b8" },
        { output: "leftstick", label: "Left stick click (LS / L3)", binding: "b9" },
        { output: "rightstick", label: "Right stick click (RS / R3)", binding: "b10" },
        { output: "dpup", label: "D-pad up", binding: "h0.1" },
        { output: "dpdown", label: "D-pad down", binding: "h0.4" },
        { output: "dpleft", label: "D-pad left", binding: "h0.8" },
        { output: "dpright", label: "D-pad right", binding: "h0.2" }
      ]
    },
    console: {
      editable: true,
      fields: [
        { id: "language", label: "Language", type: "choice", value: 1, options: [
          { value: 1, label: "English" }, { value: 2, label: "Japanese" }, { value: 3, label: "German" },
          { value: 4, label: "French" }, { value: 5, label: "Spanish" }, { value: 6, label: "Italian" }
        ] },
        { id: "country", label: "Country", type: "choice", value: 103, options: [
          { value: 103, label: "United States" }, { value: 39, label: "Great Britain" }, { value: 36, label: "Japan" }
        ] },
        { id: "time_zone", label: "Time zone", type: "choice", value: 4, options: [
          { value: 3, label: "(GMT-08:00) Pacific Time" }, { value: 4, label: "(GMT-07:00) Mountain Time" },
          { value: 25, label: "(GMT) Greenwich Mean Time" }
        ] },
        { id: "dst_off", label: "Disable daylight saving time", type: "bool", value: false },
        { id: "clock_24h", label: "24-hour clock", type: "bool", value: false },
        { id: "av_region", label: "AV region", type: "choice", value: 0x00400100, options: [
          { value: 0x00400100, label: "NTSC" }, { value: 0x00400200, label: "NTSC-J" },
          { value: 0x00400400, label: "PAL" }, { value: 0x00800300, label: "PAL 50Hz" }
        ] },
        { id: "resolution", label: "Resolution", type: "choice", value: 2, options: [
          { value: 1, label: "640x480" }, { value: 2, label: "1280x720" }, { value: 3, label: "1920x1080" }
        ] },
        { id: "widescreen", label: "Widescreen", type: "bool", value: true },
        { id: "audio_mono", label: "Mono", type: "bool", value: false },
        { id: "dolby_pro_logic", label: "Dolby Pro Logic", type: "bool", value: false },
        { id: "dolby_digital", label: "Dolby Digital", type: "bool", value: true },
        { id: "music_volume", label: "Music player volume", type: "float", value: 1 },
        { id: "parental_control", label: "Parental control", type: "bool", value: false },
        { id: "mac_address", label: "MAC address", type: "text", value: "7C:ED:8D:12:34:56", readOnly: true }
      ]
    },
    timeScalar: 1,
    recentTitles: [
      { name: "Sonic Generations", path: "/Games/Sonic Generations (World).iso", lastPlayed: 1791530000, icon: "/macxenos-icon-dark.webp", titleId: "53450848", art: { tile: "/blades-preview.jpg", back: "/macxenos-icon-dark.webp" }, dlcCount: 1, achievements: { unlocked: 12, total: 50, score: 175, maxScore: 1000 } },
      { name: "Just Cause 2", path: "/Games/Just Cause 2.iso", lastPlayed: 1791440000, icon: "", achievements: { unlocked: 3, total: 49, score: 45, maxScore: 1000 } },
      { name: "Viva Piñata", path: "/Games/Viva Pinata.iso", lastPlayed: 1790900000, icon: "" },
      { name: "Red Dead Redemption", path: "/Games/Red Dead Redemption.iso", lastPlayed: 1790500000, icon: "", achievements: { unlocked: 0, total: 50, score: 0, maxScore: 1000 } },
      { name: "Gears of War 3", path: "/Games/Gears of War 3.iso", lastPlayed: 1790100000, icon: "", achievements: { unlocked: 7, total: 50, score: 80, maxScore: 1000 } },
      { name: "Halo 3", path: "/Games/Halo 3.iso", lastPlayed: 1789900000, icon: "", titleId: "4D5307E6", dlcCount: 2, updateCount: 1, achievements: { unlocked: 1, total: 49, score: 5, maxScore: 1000 } },
      { name: "Assassin's Creed", path: "/Games/Assassins Creed.iso", lastPlayed: 1789000000, icon: "" },
      { name: "Ultra Street Fighter IV", path: "/Games/USF4.iso", lastPlayed: 1788000000, icon: "", achievements: { unlocked: 20, total: 50, score: 310, maxScore: 1000 } },
      { name: "LEGO Star Wars II", path: "/Games/LEGO Star Wars II.iso", lastPlayed: 1787000000, icon: "" }
    ],
    gameFolders: { folders: ["/Volumes/Plex/Emulation/Xbox 360 Decompressed"], scanning: false, found: 0, checked: 0, total: 0 },
    musicPlayer: { available: false, state: "idle", volume: 1 },
    audioOutputs: [
      { name: "MacBook Pro Speakers", isDefault: true },
      { name: "Studio Display Speakers", isDefault: false }
    ],
    audioInputs: [
      { name: "MacBook Pro Microphone", channels: 1, isDefault: true, isUsbMic: false },
      { name: "Logitech USB Microphone", channels: 1, isDefault: false, isUsbMic: true }
    ],
    kinect: { connected: false, audioPresent: false, motorPresent: false, model: "" },
    // In the browser the sounds come from public/dash-sounds if a developer
    // put them there (never committed).
    dashSounds: {
      status: "missing",
      error: "",
      // true skips the first-run offer; set false to see it.
      asked: true,
      pack: "Xbox 360 Blades",
      author: "squabbled",
      site: "DeckThemes"
    },
    profiles: [
      {
        xuid: "E030000012345678",
        gamertag: "dmug",
        slot: 0,
        picture: "/gamer-pictures/robot.png",
        stats: { games: 10, gamerscore: 1250, achievements: 56 }
      },
      { xuid: "E030000087654321", gamertag: "Player Two", slot: -1, picture: "" }
    ],
    gamerPictures: {
      status: "missing",
      error: "",
      pictures: 0,
      titles: 0,
      bytes: 0,
      received: 0,
      total: 116904804,
      collection: "Xbox 360 Profile Picture Collection",
      site: "the Internet Archive"
    },
    systemLanguages: [],
    textureJob: {
      running: false,
      available: true,
      state: "idle",
      phase: "idle",
      message: "Ready. Choose an upscaler above for automatic 2× textures with zero setup.",
      completed: 0,
      total: 0,
      eta_seconds: 0,
      effectivePath: "/Users/mock/Library/Application Support/macXenos/textures",
      cacheBytes: 18 * 1024 * 1024,
      hasInstalledModel: false,
      models: [
        {
          id: "pipersr-2x",
          name: "PiperSR 2×",
          description: "Fast Apple Neural Engine upscaler (0.9 MB, zero GPU impact)",
          license: "CC-BY-4.0",
          sizeBytes: 928180,
          recommended: true,
          prescanHq: false,
          installed: false,
          active: false,
          path: "/Users/mock/Library/Application Support/macXenos/models/PiperSR_2x.mlmodelc"
        },
        {
          id: "span-2x",
          name: "SPAN 2×",
          description: "Crisp texture and edge detail (0.9 MB, GPU)",
          license: "Apache-2.0",
          sizeBytes: 865018,
          recommended: false,
          prescanHq: false,
          installed: false,
          active: false,
          path: "/Users/mock/Library/Application Support/macXenos/models/2xLiveActionV1_SPAN.mlmodelc"
        },
        {
          id: "realplksr-2x",
          name: "RealPLKSR 2×",
          description: "High-detail non-hallucinating sharpening for prescans (14.4 MB, GPU)",
          license: "MIT",
          sizeBytes: 15115941,
          recommended: false,
          prescanHq: true,
          installed: false,
          active: false,
          path: "/Users/mock/Library/Application Support/macXenos/models/RealPLKSR_2x.mlmodelc"
        },
        {
          id: "realplksr-4x",
          name: "RealPLKSR 4×→2×",
          description: "Supersampled 4× ML detail downsampled cleanly to 2× (14.5 MB, GPU)",
          license: "MIT",
          sizeBytes: 15188304,
          recommended: true,
          prescanHq: true,
          installed: false,
          active: false,
          path: "/Users/mock/Library/Application Support/macXenos/models/RealPLKSR_4x.mlmodelc"
        },
        {
          id: "nomos2-esrgan-4x",
          name: "Nomos2 ESRGAN 4×→2×",
          description: "Rich photographic texture restoration supersampled to 2× (32.5 MB, Neural Engine)",
          license: "CC-BY-4.0",
          sizeBytes: 34059534,
          recommended: false,
          prescanHq: true,
          installed: false,
          active: false,
          path: "/Users/mock/Library/Application Support/macXenos/models/Nomos2_RealESRGAN_4x.mlmodelc"
        },
        {
          id: "nomos2-dat2-4x",
          name: "Nomos2 HQ DAT2 4×→2×",
          description: "Transformer-based ultra-quality prescan upscaler supersampled to 2× (37.4 MB, GPU)",
          license: "CC-BY-4.0",
          sizeBytes: 39249000,
          recommended: false,
          prescanHq: true,
          installed: false,
          active: false,
          path: "/Users/mock/Library/Application Support/macXenos/models/Nomos2_HQ_DAT2_4x.mlmodelc"
        }
      ],
      installedPacks: [],
      freeBytes: 212 * 1024 ** 3,
      currentSet: "metalfx-2x",
      saving: "on",
      cacheEntries: [
        {
          titleFolder: "Ultra Street Fighter IV [434307FC]",
          titleName: "Ultra Street Fighter IV",
          titleId: "434307FC",
          filter: "metalfx-2x",
          generated: true,
          keep: true,
          lastUsed: 1798300000,
          bytes: 12 * 1024 * 1024,
          fileCount: 412
        },
        {
          titleFolder: "Ultra Street Fighter IV [434307FC]",
          titleName: "Ultra Street Fighter IV",
          titleId: "434307FC",
          filter: "coreml-2x-PiperSR_2x",
          label: "PiperSR 2×",
          generated: true,
          keep: false,
          lastUsed: 1796300000,
          bytes: 6 * 1024 * 1024,
          fileCount: 210
        }
      ]
    },
    mac: { chip: "Apple M4 Max", lowPower: false },
    appVersion: "1.5",
    appBuild: "202611140930 (codex/metal-foundation-integration@4774abdb6)",
    updater: { available: true, asked: true },
    localNetwork: { available: true, asked: true },
    storagePaths: {
      storage_root: "/Users/player/Library/Application Support/macXenos",
      content_root: "/Users/player/Library/Application Support/macXenos/content",
      cache_root: "/Users/player/Library/Application Support/macXenos/cache_host",
      save_root: "/Users/player/Documents/macXenos/Saves",
      install_root: "/Users/player/Library/Application Support/macXenos"
    },
    installedContent: [
      {
        xuid: "0000000000000000",
        titleId: "4D5307E6",
        titleName: "Halo 3",
        icon: "",
        kind: "dlc",
        contentType: "00000002",
        fileName: "4D5307E6_MYTHIC",
        name: "Mythic Map Pack",
        bytes: 492_000_000,
        path: "/Users/player/Library/Application Support/macXenos/content/0000000000000000/4D5307E6/00000002/4D5307E6_MYTHIC"
      },
      {
        xuid: "0000000000000000",
        titleId: "4D5307E6",
        titleName: "Halo 3",
        icon: "",
        kind: "dlc",
        contentType: "00000002",
        fileName: "4D5307E6_LEGENDARY",
        name: "Legendary Map Pack",
        bytes: 518_000_000,
        path: "/Users/player/Library/Application Support/macXenos/content/0000000000000000/4D5307E6/00000002/4D5307E6_LEGENDARY"
      },
      {
        xuid: "0000000000000000",
        titleId: "4D5307E6",
        titleName: "Halo 3",
        icon: "",
        kind: "update",
        contentType: "000B0000",
        fileName: "TU_14L81V0",
        name: "Halo 3 Title Update 3",
        bytes: 8_400_000,
        path: "/Users/player/Library/Application Support/macXenos/content/0000000000000000/4D5307E6/000B0000/TU_14L81V0"
      },
      {
        xuid: "0000000000000000",
        titleId: "53450848",
        titleName: "Sonic Generations",
        icon: "/macxenos-icon-dark.webp",
        kind: "dlc",
        contentType: "00000002",
        fileName: "53450848_CASINO",
        name: "Casino Night Pinball",
        bytes: 41_500_000,
        path: "/Users/player/Library/Application Support/macXenos/content/0000000000000000/53450848/00000002/53450848_CASINO"
      }
    ],
    achievementTitles: [
      {
        titleId: "4D5307E6",
        name: "Halo 3",
        icon: "",
        xuid: "E000000000000001",
        gamertag: "Player 1",
        unlocked: 1,
        total: 3,
        score: 20,
        maxScore: 60,
        lastPlayed: 1789900000,
        items: [
          {
            id: 1,
            name: "Landfall",
            description: "Finished the first mission of the Campaign on Normal, Heroic, or Legendary.",
            unachieved: "Finish the first mission of the Campaign on Normal, Heroic, or Legendary.",
            gamerscore: 20,
            unlocked: true,
            unlockedOnline: false,
            secret: false,
            unlockTime: 1789900000,
            icon: ""
          },
          {
            id: 2,
            name: "Holdout",
            description: "Finished the second mission of the Campaign on Normal, Heroic, or Legendary.",
            unachieved: "Finish the second mission of the Campaign on Normal, Heroic, or Legendary.",
            gamerscore: 20,
            unlocked: false,
            unlockedOnline: false,
            secret: false,
            unlockTime: 0,
            icon: ""
          },
          {
            id: 3,
            name: "Iron",
            description: "Found the Iron Skull on Sierra 117.",
            unachieved: "",
            gamerscore: 20,
            unlocked: false,
            unlockedOnline: false,
            secret: true,
            unlockTime: 0,
            icon: ""
          }
        ]
      }
    ],
    allGames: []
  };
  // The folder holds a few games not played yet, besides the played ones.
  state.allGames = [
    ...state.recentTitles,
    ...["Alan Wake", "Bayonetta", "Crackdown", "Dead Rising", "Fable II", "Mass Effect"].map((name) => ({
      name,
      path: `/Volumes/Plex/Emulation/Xbox 360 Decompressed/${name}.iso`,
      lastPlayed: 0,
      icon: ""
    })),
    ...[1, 2, 3].map((disc) => ({
      name: "Final Fantasy XIII",
      path: `/Volumes/Plex/Emulation/Xbox 360 Decompressed/Final Fantasy XIII (USA) (Disc ${disc}).iso`,
      lastPlayed: 0,
      icon: "",
      disc
    }))
  ];
  return state;
}

export function mockApply(state: NativeState, message: NativeMessage): NativeState {
  switch (message.op) {
    case "profilePicture":
      return {
        ...state,
        profiles: state.profiles.map((p) => (p.xuid === message.xuid ? { ...p, picture: message.picture } : p))
      };
    case "gamerPicturesDelete":
      return { ...state, gamerPictures: { ...state.gamerPictures, status: "missing", pictures: 0, titles: 0, bytes: 0 } };
    case "gamerPicturesReveal":
      return state;
    case "gamerPicturesDownload":
      return { ...state, gamerPictures: { ...state.gamerPictures, status: "downloading", received: 41_000_000 } };
    case "gameFolderAdd":
      return { ...state, gameFolders: { ...state.gameFolders, folders: [...state.gameFolders.folders, "/Volumes/Games"] } };
    case "pickFolder": {
      const cvar = state.cvars[message.name];
      if (!cvar) return state;
      const chosen = "/Volumes/Games/Chosen";
      const storagePaths =
        message.name in state.storagePaths
          ? { ...state.storagePaths, [message.name]: chosen }
          : state.storagePaths;
      return {
        ...state,
        storagePaths,
        cvars: { ...state.cvars, [message.name]: { ...cvar, value: chosen, changed: true } }
      };
    }
    case "revealFolder":
      return state;
    case "gameFolderRemove":
      return {
        ...state,
        gameFolders: { ...state.gameFolders, folders: state.gameFolders.folders.filter((f) => f !== message.path) }
      };
    case "installedContentDelete": {
      const remaining = state.installedContent.filter(
        (item) =>
          !(
            item.xuid === message.xuid &&
            item.titleId === message.titleId &&
            item.contentType === message.contentType &&
            item.fileName === message.fileName
          )
      );
      return {
        ...state,
        installedContent: remaining,
        allGames: state.allGames.map((game) => {
          if (!game.titleId || game.titleId !== message.titleId) return game;
          const dlcCount = remaining.filter((i) => i.titleId === game.titleId && i.kind === "dlc").length;
          const updateCount = remaining.filter((i) => i.titleId === game.titleId && i.kind === "update").length;
          return {
            ...game,
            dlcCount: dlcCount || undefined,
            updateCount: updateCount || undefined
          };
        })
      };
    }
    case "installedContentReveal":
    case "installedContentRefresh":
      return state;
    case "updateOffer":
      return {
        ...state,
        updater: { ...state.updater, asked: true },
        cvars: state.cvars.check_for_updates
          ? {
              ...state.cvars,
              check_for_updates: { ...state.cvars.check_for_updates, value: message.schedule }
            }
          : state.cvars
      };
    case "dashSounds":
      return {
        ...state,
        dashSounds: {
          ...state.dashSounds,
          asked: true,
          status: message.action === "download" ? "ready" : state.dashSounds.status
        }
      };
    case "set": {
      const cvar = state.cvars[message.name];
      if (!cvar) return state;
      const next = { ...state, cvars: { ...state.cvars, [message.name]: { ...cvar, value: message.value, changed: true } } };
      if (message.name === "gpu") {
        const v = String(message.value);
        next.selectedRenderer = v === "vulkan" ? "vulkan" : "metal";
      }
      return next;
    }
    case "reset": {
      const cvar = state.cvars[message.name];
      if (!cvar) return state;
      return { ...state, cvars: { ...state.cvars, [message.name]: { ...cvar, value: cvar.defaultValue, changed: true } } };
    }
    case "resetAll": {
      const cvars = { ...state.cvars };
      for (const [name, cvar] of Object.entries(cvars)) {
        if (keptByResetAll(cvar)) continue;
        if (cvar.value !== cvar.defaultValue) cvars[name as CvarName] = { ...cvar, value: cvar.defaultValue, changed: true };
      }
      return { ...state, cvars };
    }
    case "console":
      return {
        ...state,
        console: {
          ...state.console,
          fields: state.console.fields.map((f) => (f.id === message.id ? { ...f, value: message.value } : f))
        }
      };
    case "profileSignIn":
      return {
        ...state,
        profiles: state.profiles.map((p) =>
          p.xuid === message.xuid ? { ...p, slot: message.slot } : p.slot === message.slot ? { ...p, slot: -1 } : p
        )
      };
    case "profileSignOut":
      return { ...state, profiles: state.profiles.map((p) => (p.xuid === message.xuid ? { ...p, slot: -1 } : p)) };
    case "profileRename":
      return {
        ...state,
        profiles: state.profiles.map((p) => (p.xuid === message.xuid ? { ...p, gamertag: message.gamertag } : p))
      };
    case "profileDelete":
      return { ...state, profiles: state.profiles.filter((p) => p.xuid !== message.xuid) };
    case "profileCreate":
      return {
        ...state,
        profiles: [
          ...state.profiles,
          {
            xuid: `E0300000${Date.now().toString(16).slice(-8).toUpperCase()}`, gamertag: message.gamertag,
            slot: state.profiles.some(p => p.slot === 0) ? -1 : 0,
            picture: state.profiles.length ? "" : defaultPictureUrl("cosmic")
          }
        ]
      };
    case "hotkey":
      return { ...state, hotkeys: state.hotkeys.map((h) => (h.id === message.id ? { ...h, enabled: message.enabled } : h)) };
    case "rebind":
      return { ...state, rebind: { ...state.rebind, capturing: message.output } };
    case "localNetworkOffer":
      return {
        ...state,
        localNetwork: { ...state.localNetwork, asked: true }
      };
    case "rebindCancel":
      return { ...state, rebind: { ...state.rebind, capturing: "" } };
    case "textureKeep":
      if (!state.textureJob) return state;
      return {
        ...state,
        textureJob: {
          ...state.textureJob,
          cacheEntries: (state.textureJob.cacheEntries ?? []).map((entry) =>
            entry.titleFolder === message.titleFolder && entry.filter === message.filter
              ? { ...entry, keep: message.keep }
              : entry
          )
        }
      };
    case "textureDeleteCacheEntries": {
      if (!state.textureJob) return state;
      const remove = new Set(message.entries.map((e) => `${e.titleFolder}\0${e.filter}`));
      const remaining = (state.textureJob.cacheEntries ?? []).filter(
        (entry) => !remove.has(`${entry.titleFolder}\0${entry.filter}`)
      );
      const cacheBytes = remaining.reduce((sum, entry) => sum + entry.bytes, 0);
      return {
        ...state,
        textureJob: { ...state.textureJob, cacheEntries: remaining, cacheBytes }
      };
    }
    case "action":
      if (message.id === "timeScalar" && typeof message.value === "number") {
        return { ...state, timeScalar: message.value };
      }
      return state;
    default:
      return state;
  }
}

/** A few entries for the Acknowledgements sub-blade on the dev server, which
    has no collected acknowledgements.json. */
export const mockAcknowledgements = [
  {
    name: "Xenia",
    license: "BSD-3-Clause",
    url: "https://github.com/xenia-canary/xenia-canary",
    note: "macXenos is a macOS port of Xenia Canary.",
    text: "Copyright (c) 2015, Ben Vanik.\nAll rights reserved.\n\nRedistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:\n\n* Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer."
  },
  {
    name: "SDL2",
    license: "Zlib",
    url: "https://www.libsdl.org",
    note: "",
    text: "Copyright (C) 1997-2025 Sam Lantinga <slouken@libsdl.org>\n\nThis software is provided 'as-is', without any express or implied warranty."
  },
  {
    name: "Sparkle",
    license: "MIT",
    url: "https://sparkle-project.org",
    note: "",
    text: "Copyright (c) 2006-2013 Andy Matuschak.\n\nPermission is hereby granted, free of charge, to any person obtaining a copy of this software."
  }
];
