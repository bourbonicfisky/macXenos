// The macOS handler runs against <storage_root>/themes. The browser-only
// development page uses its origin-private filesystem for the same operations.
type Request =
  | { action: "list" }
  | { action: "read"; file: string }
  | { action: "create"; file: string; name: string; text: string }
  | { action: "replace"; file: string; name: string; release: string; text: string }
  | { action: "remove"; file: string; name: string; release: string };
type Bridge = { postMessage(request: Request): Promise<unknown> };

export async function themeFile(request: Request) {
  const host = window as Window & { webkit?: { messageHandlers?: { themeFiles?: Bridge } } };
  const bridge = host.webkit?.messageHandlers?.themeFiles;
  if (bridge) return bridge.postMessage(request);
  if (!import.meta.env.DEV) throw Error("Theme storage unavailable");
  const root = await navigator.storage.getDirectory();
  const dir = await root.getDirectoryHandle("themes", { create: true });
  if (request.action === "list") {
    const files = [];
    for await (const name of (dir as FileSystemDirectoryHandle & { keys(): AsyncIterable<string> }).keys()) {
      if (name.endsWith(".macxenostheme")) files.push(name);
    }
    return files;
  }
  if (request.action === "remove") return dir.removeEntry(request.file);
  const handle = await dir.getFileHandle(request.file, { create: request.action === "create" });
  const current = await handle.getFile();
  if (request.action === "read") return current.text();
  if (request.action === "create" && current.size) throw Error("Duplicate");
  const stream = await handle.createWritable();
  await stream.write(request.text);
  await stream.close();
}
