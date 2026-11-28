import { useEffect, useState } from "react";
import { call } from "../bridge";
import { resolveBrand, type Brand, type BrandSource } from "../brands";

// Native app icons come from Swift (NSWorkspace) as PNG data URLs, fetched in
// one batch per frame and cached for the session. `null` = not installed.
const nativeIcons = new Map<string, string | null>();
const waiting = new Map<string, Set<() => void>>();
let queued = new Set<string>();
let flushScheduled = false;

function requestNative(bundleIds: string[], notify: () => void) {
  for (const id of bundleIds) {
    if (nativeIcons.has(id)) continue;
    if (!waiting.has(id)) { waiting.set(id, new Set()); queued.add(id); }
    waiting.get(id)!.add(notify);
  }
  if (!flushScheduled && queued.size) {
    flushScheduled = true;
    requestAnimationFrame(async () => {
      const ids = [...queued];
      queued = new Set();
      flushScheduled = false;
      const result = await call("icons.native", { bundleIds: ids }).catch(() => ({} as Record<string, string>));
      for (const id of ids) {
        nativeIcons.set(id, result[id] ?? null);
        waiting.get(id)?.forEach((fn) => fn());
        waiting.delete(id);
      }
    });
  }
}

function useNativeIcon(bundleIds: string[]): string | null {
  const key = bundleIds.join(",");
  const pick = () => bundleIds.map((id) => nativeIcons.get(id)).find((v) => v) ?? null;
  const [icon, setIcon] = useState<string | null>(pick);
  useEffect(() => {
    if (!bundleIds.length) return;
    setIcon(pick());
    requestNative(bundleIds, () => setIcon(pick()));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key]);
  return icon;
}

function isLight(hex: string): boolean {
  const n = parseInt(hex.replace("#", ""), 16);
  const [r, g, b] = [(n >> 16) & 255, (n >> 8) & 255, n & 255];
  return 0.2126 * r + 0.7152 * g + 0.0722 * b > 170;
}

function GlyphTile({ brand, size }: { brand: Brand; size: number }) {
  const hex = brand.icon ? `#${brand.icon.hex}` : brand.color ?? "#737373";
  const fg = isLight(hex) ? "#0a0a0a" : "#ffffff";
  return (
    <span className="logo tile" style={{ width: size, height: size, background: hex }} aria-hidden="true">
      {brand.icon
        ? <svg viewBox="0 0 24 24" width={size * 0.62} height={size * 0.62} fill={fg}><path d={brand.icon.path} /></svg>
        : <span style={{ color: fg, fontSize: size * 0.5 }}>{brand.name.slice(0, 1)}</span>}
    </span>
  );
}

export function luminance(hex: string): number {
  const n = parseInt(hex.replace("#", ""), 16);
  return 0.2126 * ((n >> 16) & 255) + 0.7152 * ((n >> 8) & 255) + 0.0722 * (n & 255);
}

/** Simple Icons that are wordmarks and blur at 16px; the app icon reads better. */
const WORDMARK = new Set(["zoom", "zohomail", "zohomeeting", "kik", "line"]);
/** Site icons that are the bare mark on transparent, so they beat the app's tiled icon. */
const BARE_IMAGE = new Set(["slack", "teams", "outlook", "vscode", "spark", "linkedin", "chatgpt", "codex"]);
/** Site icons that are a black mark on transparent: drawn in the text colour so they survive dark mode. */
const MONO_IMAGE = new Set(["chatgpt", "codex"]);

/**
 * The bare mark, no tile or background, sized for a list row.
 * Order: brand glyph in its colour → installed app icon → the brand's site icon.
 * Shows `fallback` when nothing official exists (the row's own kind icon).
 */
export function BrandMark({ source, size = 16, fallback = null }: { source: BrandSource; size?: number; fallback?: React.ReactNode }) {
  const brand = resolveBrand(source);
  const siteBrand = brand && source.url && brand.hosts?.length && !(source.bundleId && brand.bundleIds?.includes(source.bundleId.toLowerCase()));
  const glyph = brand?.icon && !WORDMARK.has(brand.id) ? brand.icon : undefined;
  const candidates = glyph ? [] : siteBrand ? brand!.bundleIds ?? [] : [...(source.bundleId ? [source.bundleId.toLowerCase()] : []), ...(brand?.bundleIds ?? [])];
  const native = useNativeIcon([...new Set(candidates)]);
  const label = brand?.name ?? source.appName ?? "";

  if (glyph) {
    const hex = `#${glyph.hex}`;
    const lum = luminance(hex);
    // Near-black or near-white brand colours (X, GitHub, Notion…) follow the text colour.
    const color = lum < 60 || lum > 235 ? "var(--ink)" : hex;
    return (
      <svg className="mark" role="img" aria-label={label} viewBox="0 0 24 24" width={size} height={size} fill={color}>
        <title>{label}</title>
        <path d={glyph.path} />
      </svg>
    );
  }
  const bare = brand?.image && BARE_IMAGE.has(brand.id);
  if (native && !bare) return <img className="mark" src={native} width={size + 2} height={size + 2} alt={label} title={label} draggable={false} />;
  if (brand?.image && MONO_IMAGE.has(brand.id)) {
    return <span className="mark mono" role="img" aria-label={label} title={label} style={{ width: size, height: size, WebkitMaskImage: `url(${brand.image})`, maskImage: `url(${brand.image})` }} />;
  }
  if (brand?.image) return <img className="mark" src={brand.image} width={size} height={size} alt={label} title={label} draggable={false} />;
  // Wordmark glyphs (zoom, ZOHO…) are unreadable at 16px: show the row's own icon instead.
  return <>{fallback}</>;
}

/**
 * Official logo for where something happened, as a tile (logo sheet).
 * Prefers the installed app's own icon, then the brand glyph, then a letter.
 * A known website wins over its browser, so the browser's icon is skipped then.
 */
export function AppLogo({ source, size = 16, title }: { source: BrandSource; size?: number; title?: string }) {
  const brand = resolveBrand(source);
  const siteBrand = brand && source.url && brand.hosts?.length && !(source.bundleId && brand.bundleIds?.includes(source.bundleId.toLowerCase()));
  // For a website, only the site's own Mac app counts (e.g. Proton Mail.app), never the browser.
  const candidates = siteBrand ? brand!.bundleIds ?? [] : [...(source.bundleId ? [source.bundleId.toLowerCase()] : []), ...(brand?.bundleIds ?? [])];
  const native = useNativeIcon([...new Set(candidates)]);
  const label = title ?? brand?.name ?? source.appName ?? "";

  if (native) return <img className="logo" src={native} width={size} height={size} alt="" title={label} draggable={false} />;
  if (brand?.image) return <img className="logo" src={brand.image} width={size} height={size} alt="" title={label} draggable={false} />;
  if (brand) return <span title={label}><GlyphTile brand={brand} size={size} /></span>;
  if (!source.appName) return null;
  return (
    <span className="logo letter" style={{ width: size, height: size, fontSize: size * 0.55 }} title={label} aria-hidden="true">
      {source.appName.slice(0, 1).toUpperCase()}
    </span>
  );
}

export { GlyphTile };
