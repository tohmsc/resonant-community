import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import {
  BOTTOM_PILL_LAYOUTS,
  BottomPillOptions,
  GLASS_ORB_POSITIONS,
  GlassOrbOptionsPanel,
  activeOrbAnchor,
  indicatorStylePatch,
  resolvedOrbOptions,
  resolvedPillLayout,
} from "../screens/DictationIndicatorPicker";
import {
  DICTATION_INDICATOR_OPTIONS,
  dictationIndicatorOptions,
  resolvedIndicatorStyle,
} from "../screens/Settings";
import type { DictationIndicatorStyle, FullSettings } from "../bridge";

// Settings › Indicators › Dictation wing: option metadata, the legacy
// `dictationAtBottom` fallback, the exhibit controls (Bottom Pill layout,
// Glass Orb look), and the mock bridge keeping the fields in step.

const ORDER: DictationIndicatorStyle[] = [
  "notch",
  "bottomPill",
  "glassOrb",
  "caretDot",
  "bezelSlit",
  "menuBarGlyph",
  "leftMarginSliver",
  "cornerChamfer",
  "windowCornerPip",
];

describe("dictation indicator options", () => {
  it("lists all nine styles in display order", () => {
    expect(DICTATION_INDICATOR_OPTIONS.map((o) => o.id)).toEqual(ORDER);
    expect(new Set(DICTATION_INDICATOR_OPTIONS.map((o) => o.id)).size).toBe(9);
  });

  it("gives classic styles a location and micro styles a point size", () => {
    const byId = Object.fromEntries(DICTATION_INDICATOR_OPTIONS.map((o) => [o.id, o]));
    expect(byId.notch).toMatchObject({ family: "classic", subtitle: "Top center", size: null });
    expect(byId.bottomPill).toMatchObject({ label: "Bottom Pill", family: "classic", subtitle: "Bottom center", size: null });
    expect(byId.glassOrb).toMatchObject({ label: "Glass Orb", family: "classic", size: "24–44 pt" });
    expect(byId.caretDot).toMatchObject({ label: "Caret Dot", size: "16×16 pt", subtitle: "Beside active cursor" });
    expect(byId.bezelSlit).toMatchObject({ label: "Bezel Slit", size: "68×2.5 pt", subtitle: "Bottom bezel hairline" });
    expect(byId.menuBarGlyph).toMatchObject({ label: "Menu Bar Glyph", size: "38×22 pt", subtitle: "Live status bar icon" });
    expect(byId.leftMarginSliver).toMatchObject({ label: "Left Margin Sliver", size: "4→22×36 pt", subtitle: "Left edge · hover lock" });
    expect(byId.cornerChamfer).toMatchObject({ label: "Corner Chamfer", size: "22×22 pt", subtitle: "Bottom-left corner" });
    expect(byId.windowCornerPip).toMatchObject({ label: "Window Corner Pip", size: "16×16 pt", subtitle: "Active window chrome" });
    const micro = DICTATION_INDICATOR_OPTIONS.filter((o) => o.family === "micro");
    expect(micro).toHaveLength(6);
    expect(micro.every((o) => o.size !== null)).toBe(true);
  });

  it("names the top style after the display's notch", () => {
    expect(dictationIndicatorOptions(true)[0].label).toBe("Top Notch");
    expect(dictationIndicatorOptions(false)[0].label).toBe("Top Bar");
    expect(dictationIndicatorOptions(undefined)[0].label).toBe("Top Bar");
    // Only the notch entry adapts; order and the rest are untouched.
    expect(dictationIndicatorOptions(false).map((o) => o.id)).toEqual(ORDER);
    expect(dictationIndicatorOptions(false).slice(1)).toEqual(DICTATION_INDICATOR_OPTIONS.slice(1));
  });
});

describe("resolvedIndicatorStyle", () => {
  it("falls back to dictationAtBottom for older configs and defaults to bottomPill", () => {
    expect(resolvedIndicatorStyle({ dictationIndicatorStyle: undefined, dictationAtBottom: true })).toBe("bottomPill");
    expect(resolvedIndicatorStyle({ dictationIndicatorStyle: undefined, dictationAtBottom: false })).toBe("notch");
    expect(resolvedIndicatorStyle({})).toBe("bottomPill");
    expect(resolvedIndicatorStyle(null)).toBe("bottomPill");
  });

  it("prefers the explicit style", () => {
    expect(resolvedIndicatorStyle({ dictationIndicatorStyle: "caretDot", dictationAtBottom: true })).toBe("caretDot");
    expect(resolvedIndicatorStyle({ dictationIndicatorStyle: "notch", dictationAtBottom: true })).toBe("notch");
  });

  it("treats an unknown style from a newer build as unset", () => {
    const future = { dictationIndicatorStyle: "hologram" as DictationIndicatorStyle, dictationAtBottom: true };
    expect(resolvedIndicatorStyle(future)).toBe("bottomPill");
  });
});

describe("mock bridge keeps the indicator fields in step", () => {
  let mock: (method: string, params: unknown) => Promise<unknown>;
  beforeEach(async () => {
    vi.resetModules();
    ({ mock } = await import("../mockBridge"));
  });

  const full = async () => (await mock("settings.full", undefined)) as FullSettings;

  it("settings.update with a style sets dictationAtBottom", async () => {
    let next = (await mock("settings.update", { patch: { dictationIndicatorStyle: "bottomPill" } })) as FullSettings;
    expect(next.dictationAtBottom).toBe(true);
    next = (await mock("settings.update", { patch: { dictationIndicatorStyle: "caretDot" } })) as FullSettings;
    expect(next).toMatchObject({ dictationIndicatorStyle: "caretDot", dictationAtBottom: false });
    expect(await mock("settings.get", undefined)).toMatchObject({ dictationAtBottom: false });
  });

  it("settings.update with only dictationAtBottom sets the style", async () => {
    let next = (await mock("settings.update", { patch: { dictationAtBottom: true } })) as FullSettings;
    expect(next.dictationIndicatorStyle).toBe("bottomPill");
    next = (await mock("settings.update", { patch: { dictationAtBottom: false } })) as FullSettings;
    expect(next.dictationIndicatorStyle).toBe("notch");
  });

  it("settings.set dictationAtBottom updates the full settings' style", async () => {
    await mock("settings.set", { key: "dictationAtBottom", value: true });
    expect(await full()).toMatchObject({ dictationAtBottom: true, dictationIndicatorStyle: "bottomPill" });
    await mock("settings.set", { key: "dictationAtBottom", value: false });
    expect(await full()).toMatchObject({ dictationAtBottom: false, dictationIndicatorStyle: "notch" });
  });

  it("settings.set of an unrelated key leaves the style alone", async () => {
    await mock("settings.update", { patch: { dictationIndicatorStyle: "bezelSlit" } });
    await mock("settings.set", { key: "showInDock", value: false });
    expect((await full()).dictationIndicatorStyle).toBe("bezelSlit");
  });
});

describe("exhibit controls", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  let host: HTMLDivElement;
  let root: Root;
  beforeEach(() => {
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });
  afterEach(() => {
    act(() => root.unmount());
    host.remove();
  });

  it("keeps dictationAtBottom in step in the saved patch", () => {
    expect(indicatorStylePatch("bottomPill")).toEqual({ dictationIndicatorStyle: "bottomPill", dictationAtBottom: true });
    expect(indicatorStylePatch("caretDot")).toEqual({ dictationIndicatorStyle: "caretDot", dictationAtBottom: false });
  });

  it("offers the pill layouts with Classic first and saves a choice", () => {
    const onChange = vi.fn();
    act(() => root.render(createElement(BottomPillOptions, { layout: resolvedPillLayout(null), onChange })));
    const panel = host.querySelector('[aria-label="Bottom Pill options"]');
    expect(panel).not.toBeNull();
    const buttons = [...panel!.querySelectorAll<HTMLButtonElement>(".set-seg-btn")];
    expect(buttons.map((b) => b.textContent)).toEqual(["Classic", "Compact", "Minimal", "Glass"]);
    expect(buttons.find((b) => b.getAttribute("aria-pressed") === "true")?.textContent).toBe("Classic");
    expect(panel!.querySelector(".di-caption")?.textContent).toMatch(/mic’s name/);
    act(() => buttons[0].click());
    expect(onChange).not.toHaveBeenCalled(); // already Classic
    act(() => buttons[2].click());
    expect(onChange).toHaveBeenLastCalledWith({ bottomPillLayout: "minimal" });
  });

  it("customizes the Glass Orb: size, tint, opacity and position", () => {
    const onChange = vi.fn();
    const options = resolvedOrbOptions({
      glassOrbSize: "large",
      glassOrbTint: "blue",
      glassOrbOpacity: 0.6,
      glassOrbPositionX: 1,
      glassOrbPositionY: 0,
    });
    act(() => root.render(createElement(GlassOrbOptionsPanel, { options, onChange })));
    const panel = host.querySelector('[aria-label="Glass Orb options"]')!;
    expect(panel).not.toBeNull();

    const sizes = [...panel.querySelectorAll<HTMLButtonElement>(".set-seg-btn")];
    expect(sizes.find((b) => b.getAttribute("aria-pressed") === "true")?.textContent).toBe("Large");
    act(() => sizes[0].click());
    expect(onChange).toHaveBeenLastCalledWith({ glassOrbSize: "small" });

    const tints = [...panel.querySelectorAll<HTMLButtonElement>(".di-swatch")];
    expect(tints).toHaveLength(7);
    const checkedTint = tints.find((t) => t.getAttribute("aria-checked") === "true")!;
    expect(checkedTint.getAttribute("aria-label")).toBe("Blue");
    expect(checkedTint.tabIndex).toBe(0);
    act(() => checkedTint.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true })));
    expect(onChange).toHaveBeenLastCalledWith({ glassOrbTint: "violet" });

    const slider = panel.querySelector<HTMLInputElement>('input[type="range"]')!;
    expect(slider.min).toBe("0.35");
    expect(panel.querySelector(".set-slider-val")?.textContent).toBe("60%");

    const spots = [...panel.querySelectorAll<HTMLButtonElement>(".di-pos-btn")];
    expect(spots).toHaveLength(8);
    expect(spots.find((s) => s.getAttribute("aria-checked") === "true")?.getAttribute("aria-label")).toBe("Bottom right");
    act(() => spots[0].click());
    expect(onChange).toHaveBeenLastCalledWith({ glassOrbPositionX: 0, glassOrbPositionY: 1 });
  });
});

describe("indicator sub-option helpers", () => {
  it("defaults the pill to Classic, as it has always looked, and ignores unknown layouts", () => {
    expect(BOTTOM_PILL_LAYOUTS[0].id).toBe("classic");
    expect(resolvedPillLayout(null)).toBe("classic");
    expect(resolvedPillLayout({ bottomPillLayout: "compact" })).toBe("compact");
    expect(resolvedPillLayout({ bottomPillLayout: "wide" as never })).toBe("classic");
  });

  it("resolves orb options with the app's defaults and clamps", () => {
    expect(resolvedOrbOptions(null)).toEqual({ size: "medium", tint: "clear", opacity: 1, x: 0.5, y: 0 });
    expect(
      resolvedOrbOptions({
        glassOrbSize: "huge" as never,
        glassOrbTint: "plaid" as never,
        glassOrbOpacity: 0.1,
        glassOrbPositionX: 3,
        glassOrbPositionY: Number.NaN,
      }),
    ).toEqual({ size: "medium", tint: "clear", opacity: 0.35, x: 1, y: 0 });
  });

  it("knows which snap spot the orb sits on", () => {
    expect(GLASS_ORB_POSITIONS.filter(Boolean)).toHaveLength(8);
    expect(activeOrbAnchor(0.5, 0)).toBe("b");
    expect(activeOrbAnchor(0, 1)).toBe("tl");
    expect(activeOrbAnchor(0.3, 0.7)).toBeNull(); // dragged somewhere in between
  });
});

describe("mock bridge clamps orb options like the app", () => {
  let mock: (method: string, params: unknown) => Promise<unknown>;
  beforeEach(async () => {
    vi.resetModules();
    ({ mock } = await import("../mockBridge"));
  });

  it("clamps opacity and position and keeps layout/tint", async () => {
    const next = (await mock("settings.update", {
      patch: { glassOrbOpacity: 0, glassOrbPositionX: -2, glassOrbPositionY: 4, glassOrbTint: "mint", bottomPillLayout: "minimal" },
    })) as FullSettings;
    expect(next).toMatchObject({
      glassOrbOpacity: 0.35,
      glassOrbPositionX: 0,
      glassOrbPositionY: 1,
      glassOrbTint: "mint",
      bottomPillLayout: "minimal",
    });
  });

  it("exposes Pin position in BottomPillOptions and unified paste-chime copy in General settings on Windows", async () => {
    const { GeneralSettings } = await import("../screens/settings/General");
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const host = document.createElement("div");
    document.body.append(host);
    document.documentElement.classList.add("platform-win");
    const root: Root = createRoot(host);
    const settle = async () => {
      for (let i = 0; i < 4; i++) {
        await act(async () => {
          await new Promise((r) => setTimeout(r, 0));
        });
      }
    };
    try {
      act(() => {
        root.render(
          createElement(GeneralSettings, {
            onOpenImport: () => {},
            onNavigate: () => {},
          }),
        );
      });
      await settle();
      expect(host.textContent).toContain("A quiet chime when recording starts, stops, and pastes.");
      expect(host.textContent).toContain("Volume for start, stop, and paste chimes.");

      act(() => {
        root.render(
          createElement(BottomPillOptions, {
            layout: "glass",
            glassCircle: true,
            hideWhenIdle: false,
            positionPinned: false,
            isAtHome: true,
            onChange: () => {},
            onCircleChange: () => {},
          }),
        );
      });
      await settle();
      expect(host.querySelector('[aria-label="Pin position"]')).not.toBeNull();
    } finally {
      document.documentElement.classList.remove("platform-win");
      act(() => root.unmount());
      host.remove();
    }
  });
});
