// Only macXenos can make a theme that runs code: it is signed with a key that
// is not in this repository (tools/build-theme.mjs). This is its public half,
// also in theme_files_mac.mm, which does the checking in the app.
const PUBLIC = "BAZTVP208ACIjoS8JwEWnNDm7Uef1BdHqqBO2TlGWVXC/WrS7BrKYFhP7ttVGFn6PCfKjrDyPfwHX0D77YSDMzY=";

type Bridge = { postMessage(request: { action: "verify"; text: string; signature: string }): Promise<unknown> };
const bytes = (base64: string) => Uint8Array.from(atob(base64), c => c.charCodeAt(0));

export async function signed(text: string, signature: unknown): Promise<boolean> {
  if (typeof signature !== "string") return false;
  // Themes straight from their sources, on the development page only.
  if (import.meta.env.DEV && signature === "development") return true;
  if (!/^[A-Za-z0-9+/]{86}==$/.test(signature)) return false;
  const bridge = (window as Window & { webkit?: { messageHandlers?: { themeFiles?: Bridge } } })
    .webkit?.messageHandlers?.themeFiles;
  try {
    if (bridge) return await bridge.postMessage({ action: "verify", text, signature }) === true;
    const key = await crypto.subtle.importKey("raw", bytes(PUBLIC), { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    return await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, bytes(signature), new TextEncoder().encode(text));
  } catch { return false; }
}
