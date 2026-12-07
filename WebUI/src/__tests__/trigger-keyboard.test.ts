import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { FullSettings } from "../bridge";
import { TriggerKeyboard, triggerChords } from "../components/TriggerKeyboard";

type S = Parameters<typeof triggerChords>[0];
const base = {
  hotkeyTrigger: "fn",
  hotkeyTriggerLabel: "fn",
  hotkeyMode: "hold",
  hotkeyAlternateTriggers: [],
  aiCommandsEnabled: true,
  hotkeyHoldLockEnabled: true,
  hotkeyDoubleTapLockEnabled: false,
  hotkeyShortcutsLegend: [
    { id: "dictate", action: "Dictate", prefix: "Hold", keys: ["fn"] },
    { id: "lock-space", action: "Hands-free", prefix: null, keys: ["fn", "Space"] },
    { id: "memo", action: "Memo", prefix: null, keys: ["fn", "⌃ Control"] },
  ],
} as unknown as NonNullable<S>;

describe("triggerChords", () => {
  it("lists Dictate, Hands-free and Memo from the app's legend", () => {
    expect(triggerChords(base)).toEqual([
      { id: "dictate", label: "Dictate", verb: "Hold", keys: ["fn"] },
      { id: "hands-free", label: "Hands-free", verb: null, keys: ["fn", "Space"] },
      { id: "memo", label: "Memo", verb: "Hold", keys: ["fn", "⌃ Control"] },
    ]);
  });

  it("uses double-tap for hands-free when that's the lock", () => {
    const s = { ...base, hotkeyHoldLockEnabled: false, hotkeyDoubleTapLockEnabled: true, hotkeyShortcutsLegend: [
      { id: "dictate", action: "Dictate", prefix: "Hold", keys: ["fn"] },
      { id: "lock-double-tap", action: "Hands-free", prefix: "Double-tap", keys: ["fn"] },
      { id: "memo", action: "Memo", prefix: null, keys: ["fn", "⌃ Control"] },
    ] } as NonNullable<S>;
    expect(triggerChords(s).find((c) => c.id === "hands-free")).toEqual({ id: "hands-free", label: "Hands-free", verb: "Double-tap", keys: ["fn"] });
  });

  it("toggle mode taps to dictate and has no separate hands-free", () => {
    const chords = triggerChords({ ...base, hotkeyMode: "toggle" } as NonNullable<S>);
    expect(chords[0]).toMatchObject({ id: "dictate", verb: "Tap" });
    expect(chords.some((c) => c.id === "hands-free")).toBe(false);
  });

  it("drops Memo while Control is a trigger key", () => {
    const s = { ...base, hotkeyTrigger: "custom:59", hotkeyTriggerLabel: "Left Control", hotkeyShortcutsLegend: [] } as unknown as NonNullable<S>;
    expect(triggerChords(s).some((c) => c.id === "memo")).toBe(false);
  });

  it("still lists the defaults for an older build with no legend", () => {
    const s = { ...base, hotkeyShortcutsLegend: undefined } as unknown as NonNullable<S>;
    expect(triggerChords(s).map((c) => c.id)).toEqual(["dictate", "hands-free", "memo"]);
    expect(triggerChords(null).map((c) => c.id)).toEqual(["dictate", "hands-free", "memo"]);
  });
});

describe("TriggerKeyboard", () => {
  it("draws the Mac corner with the trigger pressed in", () => {
    const html = renderToStaticMarkup(createElement(TriggerKeyboard, { chords: triggerChords(base), platform: "mac" }));
    expect(html).toContain("kb-panel");
    expect(html).toMatch(/data-id="fn"[^>]*data-on="true"/);
    expect(html).toContain('data-chord="dictate"');
    expect(html).toContain('data-chord="hands-free"');
    expect(html).toContain('data-chord="memo"');
    expect(html).toMatch(/data-chord="dictate"[^>]*aria-pressed="true"|aria-pressed="true"[^>]*data-chord="dictate"/);
  });

  it("shows keycaps alone for keys the corner can't show", () => {
    const right = { ...base, hotkeyTrigger: "rightOption", hotkeyTriggerLabel: "Right Option", hotkeyShortcutsLegend: [] } as unknown as FullSettings;
    const html = renderToStaticMarkup(createElement(TriggerKeyboard, { chords: triggerChords(right), platform: "mac" }));
    expect(html).not.toContain("kb-panel");
    expect(html).toContain("trig-kb-caps");
  });

  it("never draws a Mac corner on a PC", () => {
    const html = renderToStaticMarkup(createElement(TriggerKeyboard, { chords: triggerChords(base), platform: "pc" }));
    expect(html).not.toContain("kb-panel");
    expect(html).toContain("trig-kb-caps");
  });
});
