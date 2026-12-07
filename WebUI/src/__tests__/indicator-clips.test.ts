import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// The filmed indicator clips: the manifest matches the files next to
// index.html, and <IndicatorClip> picks the poster under Reduce Motion, the
// theme on screen, and nothing at all on Windows.

const BUNDLE = resolve(dirname(fileURLToPath(import.meta.url)), "../../../Sources/Resonant/WebUIBundle");
const INDICATORS = `${BUNDLE}/indicators/`;
const BUNDLE_INDEX = `${BUNDLE}/index.html`;

/** matchMedia that answers each query from `answers` (false when absent). */
const stubMedia = (answers: Record<string, boolean>) =>
  vi.stubGlobal("matchMedia", (query: string) => ({
    matches: answers[query] === true,
    media: query,
    addEventListener() {},
    removeEventListener() {},
  }));
const REDUCE = "(prefers-reduced-motion: reduce)";
const DARK = "(prefers-color-scheme: dark)";

describe("the clip manifest", () => {
  it("names every file in indicators/ and nothing else, at the sizes it records", async () => {
    const { CLIP_MANIFEST } = await import("../indicatorClips");
    const named = new Map<string, number>();
    for (const clip of CLIP_MANIFEST.clips) {
      for (const theme of ["dark", "light"] as const) {
        const file = clip.themes[theme];
        expect(file, `${clip.id} has no ${theme} files`).toBeTruthy();
        named.set(file.poster, file.posterBytes);
        if (clip.posterOnly) expect(file.gif).toBeUndefined();
        else named.set(file.gif!, file.gifBytes!);
      }
    }
    const onDisk = readdirSync(INDICATORS).filter((f) => !f.startsWith("."));
    expect(new Set(onDisk)).toEqual(new Set(named.keys()));
    for (const [name, bytes] of named) expect(statSync(INDICATORS + name).size, name).toBe(bytes);
  });

  it("films the Glass pill's states and the Labs indicators", async () => {
    const { CLIP_MANIFEST, GLASS_PILL_CHIPS, clipFor } = await import("../indicatorClips");
    for (const chip of GLASS_PILL_CHIPS) for (const id of chip.clips) expect(clipFor(id)?.labs, id).toBe(false);
    for (const id of ["notch", "glassOrb", "caretDot", "bezelSlit", "menuBarGlyph", "leftMarginSliver", "cornerChamfer", "windowCornerPip", "bottomPill-classic", "meeting-notch", "clear-glass"]) {
      expect(clipFor(id)?.labs, id).toBe(true);
    }
    expect(CLIP_MANIFEST.frameDelayCs).toBe(3);
    for (const clip of CLIP_MANIFEST.clips) expect(clip.caption && clip.alt && clip.label, clip.id).toBeTruthy();
  });

  it("keeps the clips out of index.html", () => {
    if (!existsSync(BUNDLE_INDEX)) return;
    expect(readFileSync(BUNDLE_INDEX, "utf8")).not.toContain("data:image/gif");
  });
});

describe("choosing a file", () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    document.documentElement.classList.remove("theme-light", "theme-dark", "platform-win");
  });

  it("serves the GIF, or the poster when motion is reduced or the clip is a still", async () => {
    const { clipSrc } = await import("../indicatorClips");
    expect(clipSrc("listening", "dark", false)).toBe("./indicators/listening.dark.gif");
    expect(clipSrc("listening", "light", true)).toBe("./indicators/listening.light.png");
    expect(clipSrc("idle", "dark", false)).toBe("./indicators/idle.dark.png");
    expect(clipSrc("nope", "dark", false)).toBeNull();
  });

  it("follows the app's theme first, then the system's", async () => {
    const { resolvedTheme } = await import("../indicatorClips");
    stubMedia({ [DARK]: true });
    expect(resolvedTheme()).toBe("dark");
    document.documentElement.classList.add("theme-light");
    expect(resolvedTheme()).toBe("light");
    document.documentElement.classList.replace("theme-light", "theme-dark");
    stubMedia({ [DARK]: false });
    expect(resolvedTheme()).toBe("dark");
    document.documentElement.classList.remove("theme-dark");
    expect(resolvedTheme()).toBe("light");
  });

  it("maps Labs exhibits to their clips", async () => {
    const { exhibitClipId } = await import("../indicatorClips");
    expect(exhibitClipId("dictation", "glassOrb", "glass")).toBe("glassOrb");
    expect(exhibitClipId("dictation", "bottomPill", "classic")).toBe("bottomPill-classic");
    expect(exhibitClipId("dictation", "bottomPill", "compact")).toBeNull();
    expect(exhibitClipId("meetings", "notch", "classic")).toBe("meeting-notch");
    expect(exhibitClipId("meetings", "screenEdge", "glass")).toBe("meeting");
    expect(exhibitClipId("meetings", "screenEdge", "classic")).toBeNull();
  });
});

describe("<IndicatorClip>", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  let host: HTMLDivElement;
  let root: Root;
  let IndicatorClip: typeof import("../components/IndicatorClip").IndicatorClip;

  beforeEach(async () => {
    vi.resetModules();
    ({ IndicatorClip } = await import("../components/IndicatorClip"));
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });
  afterEach(() => {
    act(() => root.unmount());
    host.remove();
    vi.unstubAllGlobals();
    document.documentElement.classList.remove("theme-light", "theme-dark", "platform-win");
  });

  const img = () => host.querySelector<HTMLImageElement>("img");

  it("plays the GIF in the theme on screen, sized in points", () => {
    stubMedia({ [DARK]: true });
    document.documentElement.classList.add("theme-light");
    act(() => root.render(createElement(IndicatorClip, { id: "working" })));
    expect(img()?.getAttribute("src")).toBe("./indicators/working.light.gif");
    expect(img()?.getAttribute("width")).toBe("360");
    expect(img()?.getAttribute("height")).toBe("200");
    expect(img()?.alt).toMatch(/\S/);
  });

  it("shows the still poster under Reduce Motion", () => {
    stubMedia({ [REDUCE]: true, [DARK]: true });
    act(() => root.render(createElement(IndicatorClip, { id: "working" })));
    expect(img()?.getAttribute("src")).toBe("./indicators/working.dark.png");
    expect(img()?.hasAttribute("data-still")).toBe(true);
  });

  it("switches files when the app changes theme", async () => {
    stubMedia({});
    document.documentElement.classList.add("theme-dark");
    act(() => root.render(createElement(IndicatorClip, { id: "notch" })));
    expect(img()?.getAttribute("src")).toBe("./indicators/notch.dark.gif");
    await act(async () => {
      document.documentElement.classList.replace("theme-dark", "theme-light");
      await new Promise((r) => setTimeout(r, 0));
    });
    expect(img()?.getAttribute("src")).toBe("./indicators/notch.light.gif");
  });

  it("renders nothing, and asks for no file, on Windows", () => {
    stubMedia({});
    document.documentElement.classList.add("platform-win");
    act(() => root.render(createElement(IndicatorClip, { id: "listening" })));
    expect(host.innerHTML).toBe("");
    expect(host.querySelector("[src*='/indicators/']")).toBeNull();
  });

  it("renders nothing for a clip it doesn't have", () => {
    stubMedia({});
    act(() => root.render(createElement(IndicatorClip, { id: "meeting-screenEdge" })));
    expect(host.innerHTML).toBe("");
  });
});
