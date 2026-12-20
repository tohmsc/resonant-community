import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import {
  DICTATION_EXHIBITS,
  MEETING_EXHIBITS,
  applyKeyAction,
  currentExhibit,
  exhibitAnnouncement,
  glassOnlyPlacard,
  goToExhibit,
  indicatorsRedirect,
  initialMuseumState,
  isInUse,
  micTipEdge,
  museumKeyAction,
  placardFor,
  resolveMuseumAnchor,
  stepExhibit,
  switchWing,
  wrapIndex,
  type MuseumState,
} from "../indicatorMuseum";
import { DICTATION_INDICATOR_OPTIONS } from "../screens/DictationIndicatorPicker";
import { MEETING_INDICATOR_OPTIONS } from "../screens/MeetingIndicatorPicker";
import { SETTINGS_PAGES } from "../screens/Settings";
import type { FullSettings } from "../bridge";

// Settings › Indicators: the museum's navigation (wrap, keys, wings, the
// exhibit in use), its deep links, and the screen itself on the mock bridge.

const at = (wing: MuseumState["wing"], dictation = 0, meetings = 0): MuseumState => ({ wing, index: { dictation, meetings } });

describe("exhibits", () => {
  it("shows every indicator the pickers offer, in the same order", () => {
    expect(DICTATION_EXHIBITS).toEqual(DICTATION_INDICATOR_OPTIONS.map((o) => o.id));
    expect(MEETING_EXHIBITS).toEqual(MEETING_INDICATOR_OPTIONS.map((o) => o.id));
  });

  it("gives every exhibit a full placard", () => {
    for (const id of DICTATION_EXHIBITS) {
      const p = placardFor("dictation", id, true);
      expect(p.name && p.line && p.size && p.where && p.bestFor && p.mic).toBeTruthy();
    }
    for (const id of MEETING_EXHIBITS) expect(placardFor("meetings", id, true).name).toBeTruthy();
    expect(placardFor("dictation", "notch", false).name).toBe("Top Bar");
    expect(placardFor("meetings", "notch", true).name).toBe("Top Notch");
  });

  it("says the pill names its mic and the rest show it on hover or for a problem", () => {
    expect(placardFor("dictation", "bottomPill", true).mic).toMatch(/always/);
    for (const id of DICTATION_EXHIBITS.filter((x) => x !== "bottomPill")) {
      expect(placardFor("dictation", id, true).mic).toMatch(/Hover.*problem/);
    }
  });

  it("lives in its own Settings page", () => {
    expect(SETTINGS_PAGES.find((p) => p.id === "indicators")).toMatchObject({ label: "Indicator" });
    expect(SETTINGS_PAGES.find((p) => p.id === "indicators")?.hidden).toBeFalsy();
  });
});

describe("museum navigation", () => {
  it("wraps an index both ways", () => {
    expect(wrapIndex(9, 9)).toBe(0);
    expect(wrapIndex(-1, 9)).toBe(8);
    expect(wrapIndex(-10, 9)).toBe(8);
    expect(wrapIndex(4, 0)).toBe(0);
    expect(wrapIndex(Number.NaN, 9)).toBe(0);
  });

  it("steps through a wing and comes round at either end", () => {
    expect(currentExhibit(stepExhibit(at("dictation", 8), 1))).toBe("notch");
    expect(currentExhibit(stepExhibit(at("dictation", 0), -1))).toBe("windowCornerPip");
    expect(currentExhibit(stepExhibit(at("dictation", 1), 1))).toBe("glassOrb");
    // Meetings has two exhibits: next from the last is the first.
    expect(currentExhibit(stepExhibit(at("meetings", 0, 1), 1))).toBe("screenEdge");
    expect(currentExhibit(stepExhibit(at("meetings", 0, 0), -1))).toBe("notch");
  });

  it("only moves the current wing", () => {
    const next = stepExhibit(at("meetings", 4, 0), 1);
    expect(next.index).toEqual({ dictation: 4, meetings: 1 });
  });

  it("maps ← → Home End, and leaves keys to controls that use them", () => {
    expect(museumKeyAction("ArrowLeft")).toEqual({ type: "step", delta: -1 });
    expect(museumKeyAction("ArrowRight")).toEqual({ type: "step", delta: 1 });
    expect(museumKeyAction("Home")).toEqual({ type: "goto", index: "first" });
    expect(museumKeyAction("End")).toEqual({ type: "goto", index: "last" });
    expect(museumKeyAction("ArrowUp")).toBeNull();
    expect(museumKeyAction("Enter", { tagName: "BUTTON" })).toBeNull();
    expect(museumKeyAction("ArrowRight", { tagName: "BUTTON" })).toEqual({ type: "step", delta: 1 });
    expect(museumKeyAction("ArrowRight", { tagName: "INPUT", type: "range" })).toBeNull();
    expect(museumKeyAction("ArrowLeft", { tagName: "BUTTON", role: "radio" })).toBeNull();
    expect(museumKeyAction("ArrowLeft", { tagName: "DIV", isContentEditable: true })).toBeNull();
  });

  it("applies key actions, Home and End included", () => {
    expect(currentExhibit(applyKeyAction(at("dictation", 3), { type: "goto", index: "last" }))).toBe("windowCornerPip");
    expect(currentExhibit(applyKeyAction(at("dictation", 3), { type: "goto", index: "first" }))).toBe("notch");
    expect(currentExhibit(applyKeyAction(at("dictation", 3), { type: "step", delta: -1 }))).toBe("glassOrb");
    expect(currentExhibit(goToExhibit(at("dictation"), 12))).toBe("caretDot");
  });

  it("switches wings and each remembers where you were", () => {
    let s = at("dictation", 5, 0);
    s = switchWing(s, "meetings");
    expect(currentExhibit(s)).toBe("screenEdge");
    s = stepExhibit(s, 1);
    s = switchWing(s, "dictation");
    expect(currentExhibit(s)).toBe("menuBarGlyph");
    s = switchWing(s, "meetings");
    expect(currentExhibit(s)).toBe("notch");
    expect(switchWing(s, "meetings")).toBe(s);
  });

  it("knows which exhibit is in use, per wing", () => {
    const inUse = { dictation: "glassOrb", meetings: "screenEdge" };
    expect(isInUse(at("dictation", 2), inUse)).toBe(true);
    expect(isInUse(at("dictation", 3), inUse)).toBe(false);
    expect(isInUse(at("meetings", 2, 0), inUse)).toBe(true);
    expect(isInUse(at("meetings", 2, 1), inUse)).toBe(false);
    expect(exhibitAnnouncement(at("dictation", 2), inUse, true)).toBe("Glass Orb, 3 of 9, Dictation wing. In use.");
    expect(exhibitAnnouncement(at("meetings", 0, 1), inUse, false)).toBe("Top Bar, 2 of 2, Meetings wing. Not in use.");
  });
});

describe("where you start and deep links", () => {
  it("opens each wing on the indicator in use", () => {
    const s = initialMuseumState({ dictation: "caretDot", meetings: "notch" });
    expect(s.wing).toBe("dictation");
    expect(s.index).toEqual({ dictation: 3, meetings: 1 });
    expect(initialMuseumState({}).index).toEqual({ dictation: 0, meetings: 0 });
    expect(initialMuseumState({ dictation: "hologram" }).index.dictation).toBe(0);
  });

  it("resolves anchors to a wing and an exhibit", () => {
    expect(resolveMuseumAnchor("glassOrb")).toEqual({ wing: "dictation", exhibit: "glassOrb" });
    expect(resolveMuseumAnchor("screenEdge")).toEqual({ wing: "meetings", exhibit: "screenEdge" });
    expect(resolveMuseumAnchor("meeting-notch")).toEqual({ wing: "meetings", exhibit: "notch" });
    expect(resolveMuseumAnchor("dictation-notch")).toEqual({ wing: "dictation", exhibit: "notch" });
    expect(resolveMuseumAnchor("notch")).toEqual({ wing: "dictation", exhibit: "notch" });
    expect(resolveMuseumAnchor("microphone-indicator")).toEqual({ wing: "dictation", exhibit: null });
    expect(resolveMuseumAnchor("recording-indicator")).toEqual({ wing: "meetings", exhibit: null });
    expect(resolveMuseumAnchor("meeting-glassOrb")).toBeNull();
    expect(resolveMuseumAnchor("personalization")).toBeNull();
    expect(resolveMuseumAnchor(null)).toBeNull();
  });

  it("starts on the linked exhibit, keeping the other wing on what's in use", () => {
    const s = initialMuseumState({ dictation: "caretDot", meetings: "notch" }, "meeting-screenEdge");
    expect(s.wing).toBe("meetings");
    expect(s.index).toEqual({ dictation: 3, meetings: 0 });
    const w = initialMuseumState({ dictation: "caretDot", meetings: "notch" }, "recording-indicator");
    expect(w.wing).toBe("meetings");
    expect(currentExhibit(w)).toBe("notch");
  });

  it("sends links to the old pickers to Indicators", () => {
    expect(indicatorsRedirect("dictation", "microphone-indicator")).toEqual({ page: "indicators", anchor: "microphone-indicator" });
    expect(indicatorsRedirect("meetings", "recording-indicator")).toEqual({ page: "indicators", anchor: "recording-indicator" });
    expect(indicatorsRedirect("general", "glassOrb")).toEqual({ page: "indicators", anchor: "glassOrb" });
    expect(indicatorsRedirect("dictation", "dictation")).toBeNull();
    expect(indicatorsRedirect("meetings", "meetings")).toBeNull();
    expect(indicatorsRedirect("privacy", "personalization")).toBeNull();
    expect(indicatorsRedirect("dictation", null)).toBeNull();
    expect(indicatorsRedirect("indicators", "glassOrb")).toBeNull();
  });
});

describe("mic tooltip edge (mirrors MicroMicDisplayPolicy)", () => {
  it("sits away from the edge each indicator hugs", () => {
    expect(micTipEdge("leftMarginSliver")).toBe("right");
    expect(micTipEdge("bezelSlit")).toBe("above");
    expect(micTipEdge("cornerChamfer")).toBe("above");
    expect(micTipEdge("caretDot")).toBe("above");
    expect(micTipEdge("windowCornerPip")).toBe("below");
    expect(micTipEdge("menuBarGlyph")).toBe("below");
    expect(micTipEdge("notch")).toBe("below");
  });

  it("follows the orb's resting spot", () => {
    expect(micTipEdge("glassOrb", { x: 0.5, y: 0 })).toBe("above");
    expect(micTipEdge("glassOrb", { x: 0.5, y: 1 })).toBe("below");
    expect(micTipEdge("glassOrb", { x: 0, y: 0.5 })).toBe("right");
    expect(micTipEdge("glassOrb", { x: 1, y: 0.5 })).toBe("left");
    expect(micTipEdge("glassOrb", { x: 1, y: 0 })).toBe("above");
  });
});

describe("IndicatorsScreen", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  let host: HTMLDivElement;
  let root: Root;
  let mock: (method: string, params: unknown) => Promise<unknown>;
  let IndicatorsScreen: typeof import("../screens/IndicatorMuseum").IndicatorsScreen;

  const settle = async () => {
    for (let i = 0; i < 4; i++) await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
  };
  const q = <T extends Element = HTMLElement>(sel: string) => host.querySelector<T>(sel);
  const title = () => q(".mu-placard h2")?.textContent;
  const clip = () => q("img.mu-clip")?.getAttribute("data-clip") ?? null;
  const chips = () => [...host.querySelectorAll(".mu-state")].map((b) => b.textContent);
  const press = (key: string, target: Element = q(".mu-case")!) =>
    act(() => { target.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true })); });

  beforeEach(async () => {
    vi.resetModules();
    // Reduced motion: no animation loop or word timer in the test.
    vi.stubGlobal("matchMedia", (query: string) => ({ matches: true, media: query, addEventListener() {}, removeEventListener() {} }));
    ({ mock } = await import("../mockBridge"));
    ({ IndicatorsScreen } = await import("../screens/IndicatorMuseum"));
    // These tests walk the full museum; the glass-only version is tested on its own below.
    await mock("settings.update", { patch: { glassOnlyIndicators: false, bottomPillLayout: "classic" } });
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });
  afterEach(() => {
    act(() => root.unmount());
    host.remove();
    vi.unstubAllGlobals();
  });

  it("offers only the Glass pill and its meeting tab when the others are parked, and links to Labs", async () => {
    const onOpenLabs = vi.fn();
    await mock("settings.update", { patch: { glassOnlyIndicators: true, bottomPillLayout: "glass" } });
    act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: "dictation-caretDot", onOpenLabs })));
    await settle();
    expect(title()).toBe("Glass Pill");
    expect(clip()).toBe("listening");
    expect(q(".mu-use")).toBeNull();
    expect(q(".mu-arrow")).toBeNull();
    expect(q(".mu-thumb")).toBeNull();
    expect(q(".mu-controls")).toBeNull(); // no layout picker
    expect(chips()).toEqual(["Listening", "Hands-free", "Words", "Working", "Error", "Meeting", "Menus"]);
    const labsBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Open Labs"));
    expect(labsBtn).toBeDefined();
    act(() => labsBtn!.click());
    expect(onOpenLabs).toHaveBeenCalledTimes(1);
    press("ArrowRight");
    expect(title()).toBe("Glass Pill");
    const meetings = [...host.querySelectorAll<HTMLButtonElement>(".mu-wing")].find((b) => b.textContent?.includes("Meetings"))!;
    act(() => meetings.click());
    expect(title()).toBe("Glass Pill");
    expect(clip()).toBe("meeting");
    expect(q('.mu-state[aria-pressed="true"]')?.textContent).toBe("Meeting");

    // Turning Additional indicators on in Labs unlocks all 9 exhibits and removes the Labs prompt.
    await mock("settings.update", { patch: { labsAllIndicatorsEnabled: true } });
    act(() => root.unmount());
    root = createRoot(host);
    act(() => root.render(createElement(IndicatorsScreen, { onOpenLabs })));
    await settle();
    expect(host.querySelectorAll(".mu-thumb")).toHaveLength(9);
    expect([...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Open Labs"))).toBeUndefined();
  });

  it("describes the call tab, not the Mac's pill, on Windows", () => {
    expect(glassOnlyPlacard("meetings").name).toBe("Glass Pill");
    expect(glassOnlyPlacard("dictation", { glassCircle: true }).size).toBe("34×34 pt");
    document.documentElement.classList.add("platform-win");
    try {
      expect(glassOnlyPlacard("dictation").name).toBe("Glass Pill");
      expect(glassOnlyPlacard("dictation", { glassCircle: true }).name).toBe("Glass Circle");
      const circle = glassOnlyPlacard("dictation", { glassCircle: true });
      expect(circle.size).toBe("60×60 px, 66×66 px while recording");
      expect(circle.line).toContain("60 px circle");
      const tab = glassOnlyPlacard("meetings");
      expect(tab.name).toBe("Glass Tab");
      expect(glassOnlyPlacard("meetings", { glassCircle: true }).name).toBe("Glass Tab");
      expect(JSON.stringify(tab)).not.toMatch(/Dock|Bottom center|red dot/);
    } finally {
      document.documentElement.classList.remove("platform-win");
    }
  });

  it("plays one filmed state of the Glass pill at a time, with its caption", async () => {
    await mock("settings.update", { patch: { glassOnlyIndicators: true, bottomPillLayout: "glass", glassPillClearGlass: false } });
    act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: "bottomPill" })));
    await settle();
    expect(host.querySelectorAll("img.mu-clip")).toHaveLength(1);
    // Reduce Motion is on in these tests, so the stage holds the still poster, in the dark theme.
    expect(q<HTMLImageElement>("img.mu-clip")?.getAttribute("src")).toBe("./indicators/listening.dark.png");
    const error = [...host.querySelectorAll<HTMLButtonElement>(".mu-state")].find((b) => b.textContent === "Error")!;
    act(() => error.click());
    expect(clip()).toBe("error-fix");
    expect(host.querySelectorAll("img.mu-clip")).toHaveLength(1);
    expect(q(".mu-caption")?.textContent).toMatch(/fix comes out with it/);
    expect(q<HTMLImageElement>("img.mu-clip")?.alt).toBeTruthy();
    act(() => root.unmount());

    // Clear glass (beta): talking shows the pill on clear glass.
    await mock("settings.update", { patch: { glassPillClearGlass: true } });
    root = createRoot(host);
    act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: "bottomPill" })));
    await settle();
    expect(clip()).toBe("clear-glass");
    await mock("settings.update", { patch: { glassPillClearGlass: false } });
  });

  it("opens on the indicator in use with its placard, and marks it in use", async () => {
    await mock("settings.update", { patch: { dictationIndicatorStyle: "caretDot" } });
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    expect(title()).toBe("Caret Dot");
    expect(q(".mu-use")?.getAttribute("aria-pressed")).toBe("true");
    expect(q(".mu-use")?.textContent).toContain("In use");
    expect(q(".mu-thumb[aria-current]")?.getAttribute("aria-label")).toBe("Caret Dot, in use");
    expect(host.querySelectorAll(".mu-thumb")).toHaveLength(9);
    expect(clip()).toBe("caretDot");
    expect(q(".mu-desk")?.getAttribute("data-placement")).toBe("center");
    expect(q(".mu-chips")).toBeNull(); // state chips belong to the Glass pill
  });

  it("walks with the arrows, the keys and the rail, and announces each exhibit", async () => {
    await mock("settings.update", { patch: { dictationIndicatorStyle: "notch" } });
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    expect(title()).toBe("Top Notch");
    expect(q(".mu-arrow.prev")?.getAttribute("aria-label")).toBe("Previous: Window Corner Pip");
    act(() => q<HTMLButtonElement>(".mu-arrow.next")!.click());
    expect(title()).toBe("Bottom Pill");
    press("ArrowRight");
    expect(title()).toBe("Glass Orb");
    expect(q('[aria-live="polite"]')?.textContent).toBe("Glass Orb, 3 of 9, Dictation wing. Not in use.");
    press("ArrowLeft");
    press("ArrowLeft");
    press("ArrowLeft");
    expect(title()).toBe("Window Corner Pip");
    press("Home");
    expect(title()).toBe("Top Notch");
    act(() => host.querySelectorAll<HTMLButtonElement>(".mu-thumb")[6].click());
    expect(title()).toBe("Left Margin Sliver");
  });

  it("puts the exhibit's own controls in the case", async () => {
    act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: "glassOrb" })));
    await settle();
    expect(title()).toBe("Glass Orb");
    const orb = q('[aria-label="Glass Orb options"]');
    expect(orb).not.toBeNull();
    // Arrow keys inside the tint radios move the tint, not the museum.
    const tint = q<HTMLButtonElement>('.di-swatch[aria-checked="true"]')!;
    press("ArrowRight", tint);
    expect(title()).toBe("Glass Orb");
    act(() => q<HTMLButtonElement>(".mu-arrow.prev")!.click());
    expect(title()).toBe("Bottom Pill");
    expect(q('[aria-label="Glass Orb options"]')).toBeNull();
    expect(q('[aria-label="Bottom Pill options"]')).not.toBeNull();
    expect(clip()).toBe("bottomPill-classic");
    act(() => q<HTMLButtonElement>(".mu-arrow.prev")!.click());
    expect(q(".mu-controls")).toBeNull();
  });

  it("uses an exhibit, keeping dictationAtBottom in step", async () => {
    await mock("settings.update", { patch: { dictationIndicatorStyle: "notch" } });
    act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: "bottomPill" })));
    await settle();
    const use = q<HTMLButtonElement>(".mu-use")!;
    expect(use.getAttribute("aria-pressed")).toBe("false");
    expect(use.textContent).toBe("Use this");
    act(() => use.click());
    await settle();
    expect(q(".mu-use")?.getAttribute("aria-pressed")).toBe("true");
    const saved = (await mock("settings.full", undefined)) as FullSettings;
    expect(saved).toMatchObject({ dictationIndicatorStyle: "bottomPill", dictationAtBottom: true });
    expect(q(".mu-thumb[aria-current]")?.getAttribute("aria-label")).toBe("Bottom Pill, in use");
  });

  it("has a Meetings wing with its own exhibit in use", async () => {
    await mock("settings.update", { patch: { meetingIndicatorStyle: "screenEdge", notchHidden: true } });
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    const wings = [...host.querySelectorAll<HTMLButtonElement>(".mu-wing")];
    expect(wings.map((w) => w.getAttribute("aria-pressed"))).toEqual(["true", "false"]);
    act(() => wings[1].click());
    expect(title()).toBe("Screen Edge");
    expect(host.querySelectorAll(".mu-thumb")).toHaveLength(2);
    expect(q(".mu-use")?.getAttribute("aria-pressed")).toBe("true");
    // The classic screen edge is a web view, not filmed: the stage draws its wireframe.
    expect(clip()).toBeNull();
    expect(q(".mu-wire .di-art")).not.toBeNull();
    press("ArrowRight");
    expect(clip()).toBe("meeting-notch");
    expect(q(".mu-desk")?.getAttribute("data-placement")).toBe("topCenter");
    expect(q(".mu-note")?.textContent).toMatch(/screen edge until you turn it back on/);
    act(() => q<HTMLButtonElement>(".mu-use")!.click());
    await settle();
    expect(((await mock("settings.full", undefined)) as FullSettings).meetingIndicatorStyle).toBe("notch");
    // Back in Dictation, where you left it.
    act(() => wings[0].click());
    expect(q(".mu-thumb[aria-current]")).not.toBeNull();
  });

  it("films the Labs exhibits, and draws the layouts that have no clip", async () => {
    await mock("settings.update", { patch: { bottomPillLayout: "compact" } });
    act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: "bottomPill" })));
    await settle();
    expect(clip()).toBeNull();
    expect(q(".mu-wire .di-art")).not.toBeNull();
    for (const [anchor, id] of [["notch", "notch"], ["glassOrb", "glassOrb"], ["menuBarGlyph", "menuBarGlyph"], ["leftMarginSliver", "leftMarginSliver"]]) {
      act(() => root.unmount());
      root = createRoot(host);
      act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: anchor })));
      await settle();
      expect(clip()).toBe(id);
    }
  });

  it("lets users pin or unpin the indicator display in both Glass-only and full museum modes", async () => {
    const pickDisplay = async (value: string) => {
      const sel = q<HTMLSelectElement>('select[aria-label="Indicator display"]')!;
      await act(async () => {
        sel.value = value;
        sel.dispatchEvent(new Event("change", { bubbles: true }));
      });
      await settle();
    };

    // Glass-only mode shows the Display section and round-trips pinnedDisplayId.
    await mock("settings.update", { patch: { glassOnlyIndicators: true, bottomPillLayout: "glass", pinnedDisplayId: null } });
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    const glassSelect = q<HTMLSelectElement>('select[aria-label="Indicator display"]');
    expect(glassSelect).not.toBeNull();
    expect(glassSelect?.value).toBe("__follow__");
    expect([...glassSelect!.options].map((o) => o.textContent)).toEqual([
      "Follow active screen",
      "Built-in Retina Display (Primary)",
      "Studio Display",
    ]);

    await pickDisplay("2");
    expect(((await mock("settings.full", undefined)) as FullSettings).pinnedDisplayId).toBe(2);
    expect(q("#sec-display .set small")?.textContent).toContain("Pinned to Studio Display");

    await pickDisplay("__follow__");
    expect(((await mock("settings.full", undefined)) as FullSettings).pinnedDisplayId).toBeNull();
    expect(q("#sec-display .set small")?.textContent).toContain("Follows your active app");
    act(() => root.unmount());

    // Full museum mode + disconnected pinned display + Refresh button.
    await mock("settings.update", { patch: { glassOnlyIndicators: false, labsAllIndicatorsEnabled: true, pinnedDisplayId: 999 } });
    root = createRoot(host);
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    const fullSelect = q<HTMLSelectElement>('select[aria-label="Indicator display"]')!;
    expect(fullSelect.value).toBe("999");
    expect([...fullSelect.options].map((o) => o.textContent)).toContain("Disconnected display");
    expect(q("#sec-display .set small")?.textContent).toContain("isn’t connected right now");

    const meetings = [...host.querySelectorAll<HTMLButtonElement>(".mu-wing")].find((b) => b.textContent?.includes("Meetings"))!;
    act(() => meetings.click());
    expect(q('select[aria-label="Indicator display"]')).not.toBeNull();

    await mock("settings.update", { patch: { pinnedDisplayId: 1 } });
    const refreshBtn = [...q("#sec-display")!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Refresh")!;
    await act(async () => { refreshBtn.click(); });
    await settle();
    expect(q<HTMLSelectElement>('select[aria-label="Indicator display"]')?.value).toBe("1");
  });

  it("lets users switch between Glass Pill and Glass Circle in Glass-only mode and configure circle controls", async () => {
    await mock("settings.update", {
      patch: {
        glassOnlyIndicators: true,
        bottomPillLayout: "glass",
        glassCircleEnabled: false,
        glassCircleHideWhenIdle: false,
        glassCirclePositionPinned: false,
      },
    });
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();

    // Default: Glass Pill with real filmed clip and no circle child switches yet.
    expect(title()).toBe("Glass Pill");
    expect(clip()).toBe("listening");
    expect(q("#sec-glass-form")).not.toBeNull();
    expect(q('[aria-label="Hide when idle"]')).toBeNull();

    const shapeBtns = [...q('[aria-label="Indicator shape"]')!.querySelectorAll<HTMLButtonElement>("button")];
    const pillBtn = shapeBtns.find((b) => b.textContent?.includes("Glass Pill"))!;
    const circleBtn = shapeBtns.find((b) => b.textContent?.includes("Glass Circle"))!;
    expect(pillBtn.getAttribute("aria-pressed")).toBe("true");
    expect(circleBtn.getAttribute("aria-pressed")).toBe("false");

    // Switch to Glass Circle: updates placard, shows circle preview + chips, and reveals child controls.
    act(() => circleBtn.click());
    await settle();
    expect(((await mock("settings.full", undefined)) as FullSettings).glassCircleEnabled).toBe(true);
    expect(title()).toBe("Glass Circle");
    expect(clip()).toBeNull();
    expect(q("svg.gc")).not.toBeNull();
    expect(chips()).toEqual(["Listening", "Hands-free", "Working", "Meeting"]);

    const hideSw = q<HTMLElement>('[aria-label="Hide when idle"]')!;
    const pinSw = q<HTMLElement>('[aria-label="Pin position"]')!;
    expect(hideSw).not.toBeNull();
    expect(pinSw).not.toBeNull();
    const atDefaultBtn = [...q("#sec-glass-form")!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("At default spot"));
    expect(atDefaultBtn?.disabled).toBe(true);

    act(() => hideSw.click());
    await settle();
    act(() => pinSw.click());
    await settle();
    const afterToggles = (await mock("settings.full", undefined)) as FullSettings;
    expect(afterToggles.glassCircleHideWhenIdle).toBe(true);
    expect(afterToggles.glassCirclePositionPinned).toBe(true);

    // When moved off home, Reset position becomes enabled and sends resetGlassCirclePosition.
    await mock("settings.update", { patch: { isGlassCircleAtHome: false } });
    act(() => root.unmount());
    root = createRoot(host);
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    const resetBtn = [...q("#sec-glass-form")!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Reset position"))!;
    expect(resetBtn.disabled).toBe(false);
    act(() => resetBtn.click());
    await settle();
    expect(((await mock("settings.full", undefined)) as FullSettings).isGlassCircleAtHome).toBe(true);

    // Switch back to Glass Pill: restores the filmed pill clip.
    const pillBack = [...q('[aria-label="Indicator shape"]')!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Glass Pill"))!;
    act(() => pillBack.click());
    await settle();
    expect(((await mock("settings.full", undefined)) as FullSettings).glassCircleEnabled).toBe(false);
    expect(title()).toBe("Glass Pill");
    expect(clip()).toBe("listening");
    expect(q("svg.gc")).toBeNull();
  });

  it("offers Capsule and Circle shape controls for Bottom Pill in full museum mode and previews Circle on Meetings wing", async () => {
    await mock("settings.update", {
      patch: {
        glassOnlyIndicators: false,
        labsAllIndicatorsEnabled: true,
        dictationIndicatorStyle: "bottomPill",
        bottomPillLayout: "glass",
        glassCircleEnabled: false,
      },
    });
    act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: "bottomPill" })));
    await settle();

    const shapeGroup = q('[aria-labelledby="di-pill-shape"]');
    expect(shapeGroup).not.toBeNull();
    const circleShapeBtn = [...shapeGroup!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Circle"))!;
    act(() => circleShapeBtn.click());
    await settle();

    const saved = (await mock("settings.full", undefined)) as FullSettings;
    expect(saved).toMatchObject({
      dictationIndicatorStyle: "bottomPill",
      dictationAtBottom: true,
      bottomPillLayout: "glass",
      glassCircleEnabled: true,
    });
    expect(title()).toBe("Glass Circle");
    expect(q("svg.gc")).not.toBeNull();
    expect(q('[aria-label="Hide when idle"]')).not.toBeNull();
    expect(q('[aria-label="Pin position"]')).not.toBeNull();

    // Switching to Meetings wing (screenEdge) while dictation uses bottomPill + glass shows Glass Circle.
    const meetings = [...host.querySelectorAll<HTMLButtonElement>(".mu-wing")].find((b) => b.textContent?.includes("Meetings"))!;
    act(() => meetings.click());
    expect(title()).toBe("Glass Circle");
    expect(q("svg.gc")).not.toBeNull();

    // Switching layout away from Glass clears glassCircleEnabled so non-Glass layouts/styles don't stay stuck on Circle.
    const dictation = [...host.querySelectorAll<HTMLButtonElement>(".mu-wing")].find((b) => b.textContent?.includes("Dictation"))!;
    act(() => dictation.click());
    const classicBtn = [...q('[aria-labelledby="di-pill-layout"]')!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Classic")!;
    act(() => classicBtn.click());
    await settle();
    expect(((await mock("settings.full", undefined)) as FullSettings).glassCircleEnabled).toBe(false);

    // Re-enable Glass + Circle, step to Glass Orb and click "Use this": also clears glassCircleEnabled and keeps Meetings on Screen Edge.
    const glassBtn = [...q('[aria-labelledby="di-pill-layout"]')!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Glass")!;
    act(() => glassBtn.click());
    await settle();
    const circleBtnAgain = [...q('[aria-labelledby="di-pill-shape"]')!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Circle"))!;
    act(() => circleBtnAgain.click());
    await settle();
    act(() => q<HTMLButtonElement>(".mu-arrow.next")!.click());
    expect(title()).toBe("Glass Orb");
    act(() => q<HTMLButtonElement>(".mu-use")!.click());
    await settle();
    const orbSaved = (await mock("settings.full", undefined)) as FullSettings;
    expect(orbSaved).toMatchObject({ dictationIndicatorStyle: "glassOrb", glassCircleEnabled: false });

    // Even if glassCircleEnabled were enabled while dictationIndicatorStyle is glassOrb, Meetings Screen Edge does not preview Circle.
    await mock("settings.update", { patch: { glassCircleEnabled: true } });
    act(() => root.unmount());
    root = createRoot(host);
    act(() => root.render(createElement(IndicatorsScreen, { initialAnchor: "screenEdge" })));
    await settle();
    expect(title()).toBe("Screen Edge");
    expect(q("svg.gc")).toBeNull();
  });

  it("shows Labs telemetry disclosure before activating Glass Circle when needed and hides it when already enabled or under HIPAA", async () => {
    await mock("settings.update", {
      patch: {
        glassOnlyIndicators: true,
        glassCircleEnabled: false,
        analyticsEnabled: true,
        hipaaMode: false,
        extendedTelemetryEnabled: false,
      },
    });
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    expect(q("#sec-glass-form")?.textContent).toContain("Labs telemetry");
    act(() => root.unmount());

    await mock("settings.update", { patch: { extendedTelemetryEnabled: true } });
    root = createRoot(host);
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    expect(q("#sec-glass-form")?.textContent).not.toContain("Labs telemetry");
    act(() => root.unmount());

    await mock("settings.update", { patch: { extendedTelemetryEnabled: false, hipaaMode: true } });
    root = createRoot(host);
    act(() => root.render(createElement(IndicatorsScreen, {})));
    await settle();
    expect(q("#sec-glass-form")?.textContent).not.toContain("Labs telemetry");
  });

  it("shows Glass Circle controls with Pin position for Dictation on Windows while keeping Meetings on Glass Tab", async () => {
    await mock("settings.update", {
      patch: {
        glassOnlyIndicators: true,
        bottomPillLayout: "glass",
        glassCircleEnabled: true,
        isGlassCircleAtHome: false,
        glassCirclePositionPinned: false,
      },
    });
    document.documentElement.classList.add("platform-win");
    try {
      act(() => root.render(createElement(IndicatorsScreen, {})));
      await settle();

      expect(title()).toBe("Glass Circle");
      expect(q("svg.gc")).not.toBeNull();
      expect(chips()).toEqual(["Listening", "Hands-free", "Working"]);
      expect(q("#sec-glass-form")).not.toBeNull();
      expect(q("#sec-glass-form")?.textContent).toContain("top center");
      expect(q('[aria-label="Hide when idle"]')).not.toBeNull();
      const pinSw = q<HTMLElement>('[aria-label="Pin position"]');
      expect(pinSw).not.toBeNull();

      act(() => pinSw!.click());
      await settle();
      expect(((await mock("settings.full", undefined)) as FullSettings).glassCirclePositionPinned).toBe(true);

      // Reset position remains enabled and still works while pinned.
      const resetBtn = [...q("#sec-glass-form")!.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Reset position"));
      expect(resetBtn).toBeDefined();
      expect(resetBtn?.disabled).toBe(false);
      act(() => resetBtn!.click());
      await settle();
      expect(((await mock("settings.full", undefined)) as FullSettings).isGlassCircleAtHome).toBe(true);

      const meetings = [...host.querySelectorAll<HTMLButtonElement>(".mu-wing")].find((b) => b.textContent?.includes("Meetings"))!;
      act(() => meetings.click());
      expect(title()).toBe("Glass Tab");
      expect(q("svg.gc")).toBeNull();
      expect(q("#sec-glass-form")).toBeNull();
    } finally {
      document.documentElement.classList.remove("platform-win");
    }
  });
});
