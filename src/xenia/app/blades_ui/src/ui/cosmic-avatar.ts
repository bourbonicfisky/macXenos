import { useEffect, useState } from "react";
import { defaultPictureUrl } from "../default-pictures";

export const cosmicIcon = defaultPictureUrl("cosmic");

// The native picker copies the original PNG into the profile. Its versioned
// URL identifies a revision, but only the file contents identify the picture.
async function matchesTile(picture: string) {
  const read = async (url: string) => {
    const response = await fetch(url);
    if (!response.ok) throw Error("Picture unavailable");
    return new Uint8Array(await response.arrayBuffer());
  };
  const [tile, original] = await Promise.all([read(picture), read(cosmicIcon)]);
  return tile.length === original.length && tile.every((byte, i) => byte === original[i]);
}

// Share the byte comparison across the award, profile cards and theme icons.
// A new picture gets a new URL, even when the same profile changes it.
const checks = new Map<string, Promise<boolean>>();
const cosmicName = (name: string) => name.trim().toLowerCase() === "cosmic";

export function isCosmic(gamertag: string, picture: string) {
  if (!cosmicName(gamertag)) return false;
  if (picture === cosmicIcon) return true;
  if (!picture.startsWith("/content/")) return false;
  let check = checks.get(picture);
  if (!check) {
    check = matchesTile(picture).catch(() => {
      checks.delete(picture);
      return false;
    });
    if (checks.size >= 32) checks.delete(checks.keys().next().value!);
    checks.set(picture, check);
  }
  return check;
}

export function useCosmicAvatar(gamertag = "", picture = "") {
  const [verified, setVerified] = useState("");
  useEffect(() => {
    const match = isCosmic(gamertag, picture);
    if (typeof match === "boolean") return;
    let stale = false;
    void match.then(ok => { if (!stale) setVerified(ok ? picture : ""); });
    return () => { stale = true; };
  }, [gamertag, picture]);
  return cosmicName(gamertag) && !!picture && (picture === cosmicIcon || picture === verified);
}
