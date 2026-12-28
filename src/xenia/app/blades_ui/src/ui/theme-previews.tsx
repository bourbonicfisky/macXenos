import { createContext, useContext, useEffect, useState } from "react";
import { inApp, SHOWN_EVENT } from "../native";
import { DetailVisible } from "./menu-presentation";
import { catalog, parseEntries, previewFile, type Entry } from "./theme-updates";

// WebKit persists these small thumbnails independently of the installed
// packages. At most 100 compressed images, each under 20 KiB of text.
const cacheKey = "macxenos-theme-gallery";
type Gallery = { entries: Entry[]; images: Record<string, string> };
const imageKey = (e: Entry) => e.preview + "@" + e.release;
const valid = (value: unknown): value is string =>
  typeof value === "string" && value.length <= 20_480 && /^data:image\/jpeg;base64,[A-Za-z0-9+/]+=*$/.test(value);

function cached(): Gallery {
  try {
    const data = JSON.parse(localStorage.getItem(cacheKey) ?? "null");
    const entries = parseEntries(data.entries);
    const images: Record<string, string> = {};
    for (const entry of entries) {
      const key = imageKey(entry);
      if (entry.preview && valid(data.images?.[key])) images[key] = data.images[key];
    }
    return { entries, images };
  } catch { return { entries: [], images: {} }; }
}

async function thumbnail(file: string) {
  const blob = await previewFile(file);
  const url = URL.createObjectURL(blob);
  try {
    const img = new Image();
    img.src = url;
    await img.decode();
    if (img.naturalWidth > 1280 || img.naturalHeight > 720) throw Error("Dimensions");
    const canvas = document.createElement("canvas");
    canvas.width = 288;
    canvas.height = 162;
    const ctx = canvas.getContext("2d")!;
    const scale = Math.max(288 / img.naturalWidth, 162 / img.naturalHeight);
    const w = img.naturalWidth * scale, h = img.naturalHeight * scale;
    ctx.drawImage(img, (288-w)/2, (162-h)/2, w, h);
    for (const quality of [.83, .62, .38]) {
      const src = canvas.toDataURL("image/jpeg", quality);
      if (valid(src)) return src;
    }
    throw Error("Size");
  } finally { URL.revokeObjectURL(url); }
}

export const ThemePreviews = createContext(new Map<string, string>());
export function ThemeThumbnail({ name, fallback }: { name?: string; fallback?: string }) {
  const previews = useContext(ThemePreviews);
  const src = name ? previews.get(name) ?? fallback : "/blades-preview.jpg";
  return src ? <img className="theme-thumbnail" src={src} alt="" /> : null;
}

export function useGallery() {
  const visible = useContext(DetailVisible);
  const [gallery, setGallery] = useState(cached);
  const [online, setOnline] = useState(false);
  const [retry, setRetry] = useState(0);
  useEffect(() => {
    if (!visible) { setOnline(false); return; }
    // WKWebView can report hidden while the overlay is active. In the
    // emulator its explicit show/hide messages control network activity.
    let shown = true;
    let generation = 0;
    function stop() { generation++; setOnline(false); }
    async function refresh() {
      stop();
      if (!shown || !navigator.onLine || (!inApp() && document.hidden)) return;
      const visit = generation;
      const entries = await catalog().catch(() => null);
      if (!entries || visit !== generation) return;
      setOnline(true);
      const previous = cached();
      const images: Record<string, string> = {};
      const missing = new Map<string, string>();
      for (const entry of entries) {
        if (!entry.preview) continue;
        const key = imageKey(entry);
        if (previous.images[key]) images[key] = previous.images[key];
        else missing.set(key, entry.preview);
      }
      const publish = () => {
        const next = { entries, images: { ...images } };
        setGallery(next);
        try { localStorage.setItem(cacheKey, JSON.stringify(next)); } catch { /* Session only. */ }
      };
      publish();
      // Limit concurrent image decodes. An unavailable preview never blocks installation.
      const queue = Array.from(missing);
      while (queue.length && visit === generation) {
        await Promise.all(queue.splice(0, 4).map(async ([key, file]) => {
          try { images[key] = await thumbnail(file); } catch { /* Retry next visit. */ }
        }));
        if (visit === generation) publish();
      }
    }
    const show = () => { shown = true; void refresh(); };
    const hide = () => { shown = false; stop(); };
    void refresh();
    window.addEventListener("online", refresh);
    window.addEventListener("offline", stop);
    window.addEventListener(SHOWN_EVENT, show);
    window.addEventListener("xenia-hidden", hide);
    if (!inApp()) document.addEventListener("visibilitychange", refresh);
    return () => {
      generation++;
      window.removeEventListener("online", refresh);
      window.removeEventListener("offline", stop);
      window.removeEventListener(SHOWN_EVENT, show);
      window.removeEventListener("xenia-hidden", hide);
      document.removeEventListener("visibilitychange", refresh);
    };
  }, [visible, retry]);
  const previews = new Map<string, string>();
  for (const entry of gallery.entries) {
    const image = gallery.images[imageKey(entry)];
    if (image) previews.set(entry.name, image);
  }
  return { entries: gallery.entries, previews, online, refresh: () => setRetry(n => n+1) };
}
