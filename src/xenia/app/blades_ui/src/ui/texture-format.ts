import { t } from "../i18n";

export function formatTextureBytes(bytes: number): string {
  if (bytes >= 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024 * 1024)).toFixed(1)} GB`;
  if (bytes >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  if (bytes >= 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${bytes} B`;
}

export function textureFilterLabel(filter: string, label = ""): string {
  if (label) return label;
  switch (filter) {
    case "dumps":
      return t("textures.cacheManager.dumps");
    case "captures":
      return t("textures.cacheManager.captures");
    case "metalfx-2x":
      return t("textures.filter.metalfx");
    case "sharp-2x":
      return t("textures.filter.sharp");
    case "coreml-2x":
      return t("textures.filter.coreml");
    default:
      return filter;
  }
}
