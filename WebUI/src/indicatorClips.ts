// The real indicators, filmed. `scripts/indicator_clips/capture.sh` films the
// shipping SwiftUI views (IndicatorClipCaptureTests) in dark and light and
// writes one GIF plus a still poster per clip and theme next to index.html, in
// `WebUIBundle/indicators/`. This file reads their manifest and picks the file
// to show: the poster under Reduce Motion, the GIF otherwise, in the theme the
// app is showing. Windows has no clips (the indicators there are drawn
// differently), so nothing here asks for one.

import { useEffect, useState } from "react";
import manifest from "./indicator-clips.json";
import { isWindowsPlatform } from "./platform";

export type ClipTheme = "dark" | "light";
export type ClipPlacement = "center" | "bottomCenter" | "topCenter" | "topTrailing" | "leading" | "bottomLeading";

export interface ClipFile {
  poster: string;
  posterBytes: number;
  pixelWidth: number;
  pixelHeight: number;
  gif?: string;
  gifBytes?: number;
  frames?: number;
}

export interface IndicatorClipInfo {
  id: string;
  label: string;
  caption: string;
  alt: string;
  labs: boolean;
  posterOnly: boolean;
  /** Where the indicator sits on its stage; Settings anchors the clip the same way. */
  placement: ClipPlacement;
  /** Stage size in points; the files are 2x. */
  width: number;
  height: number;
  durationMs: number;
  sourceHash: string;
  themes: Record<ClipTheme, ClipFile>;
}

export interface IndicatorClipManifest {
  frameDelayCs: number;
  sourceHash: string;
  sourceFiles: string[];
  clips: IndicatorClipInfo[];
  uncaptured: Record<string, string>;
}

export const CLIP_MANIFEST = manifest as IndicatorClipManifest;

/** Where the clips live, relative to index.html (and served there by the dev server). */
export const CLIP_DIR = "./indicators/";

const byId = new Map(CLIP_MANIFEST.clips.map((c) => [c.id, c]));

export function clipFor(id: string | null | undefined): IndicatorClipInfo | null {
  return (id && byId.get(id)) || null;
}

/** The file for a clip: the poster when motion is reduced (or the clip has no GIF), else the GIF. */
export function clipSrc(id: string, theme: ClipTheme, reduced: boolean): string | null {
  const clip = clipFor(id);
  if (!clip) return null;
  const file = clip.themes[theme];
  return CLIP_DIR + (reduced || !file.gif ? file.poster : file.gif);
}

/* ── the Glass pill's states ───────────────────────────────────────────── */

export interface ClipChip {
  id: string;
  label: string;
  /** Played in turn, one at a time. */
  clips: readonly string[];
}

/** The state chips under the Glass pill on the stage. */
export const GLASS_PILL_CHIPS: readonly ClipChip[] = [
  { id: "listening", label: "Listening", clips: ["listening"] },
  { id: "hands-free", label: "Hands-free", clips: ["hands-free"] },
  { id: "words", label: "Words", clips: ["live-words"] },
  { id: "working", label: "Working", clips: ["working"] },
  { id: "error", label: "Error", clips: ["error-fix"] },
  { id: "meeting", label: "Meeting", clips: ["meeting", "meeting-hover"] },
  { id: "menus", label: "Menus", clips: ["hover-models", "hover-mode"] },
];

/** The clip that shows a Labs exhibit, or null when it is drawn as a wireframe instead. */
export function exhibitClipId(
  wing: "dictation" | "meetings",
  exhibit: string,
  pillLayout: string,
): string | null {
  if (wing === "meetings") {
    if (exhibit === "notch") return "meeting-notch";
    // With the Glass layout the screen-edge meeting indicator is the Glass pill itself.
    if (exhibit === "screenEdge") return pillLayout === "glass" ? "meeting" : null;
    return null;
  }
  if (exhibit === "bottomPill") return pillLayout === "classic" ? "bottomPill-classic" : null;
  return clipFor(exhibit) ? exhibit : null;
}

/* ── what the app is showing ───────────────────────────────────────────── */

const REDUCE_QUERY = "(prefers-reduced-motion: reduce)";
const DARK_QUERY = "(prefers-color-scheme: dark)";

const media = (query: string) => (typeof matchMedia === "function" ? matchMedia(query) : null);

export function prefersReducedMotion(): boolean {
  return media(REDUCE_QUERY)?.matches === true;
}

/** The theme on screen: the app's own choice (`.theme-light` / `.theme-dark` on <html>), else the system's. */
export function resolvedTheme(): ClipTheme {
  const html = typeof document !== "undefined" ? document.documentElement : null;
  if (html?.classList.contains("theme-light")) return "light";
  if (html?.classList.contains("theme-dark")) return "dark";
  return media(DARK_QUERY)?.matches ? "dark" : "light";
}

function useMediaQuery(query: string): boolean {
  const [matches, setMatches] = useState(() => media(query)?.matches === true);
  useEffect(() => {
    const mq = media(query);
    if (!mq) return;
    const on = () => setMatches(mq.matches);
    on();
    mq.addEventListener?.("change", on);
    return () => mq.removeEventListener?.("change", on);
  }, [query]);
  return matches;
}

export function useReducedMotion(): boolean {
  return useMediaQuery(REDUCE_QUERY);
}

/** `resolvedTheme()`, kept current as the app or the system changes appearance. */
export function useResolvedTheme(): ClipTheme {
  const systemDark = useMediaQuery(DARK_QUERY);
  const [theme, setTheme] = useState<ClipTheme>(resolvedTheme);
  useEffect(() => {
    setTheme(resolvedTheme());
    if (typeof MutationObserver !== "function" || typeof document === "undefined") return;
    const observer = new MutationObserver(() => setTheme(resolvedTheme()));
    observer.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
    return () => observer.disconnect();
  }, [systemDark]);
  return theme;
}

/** True where clips can be shown: the Mac app (and its previews), never Windows. */
export const clipsAvailable = () => !isWindowsPlatform();
