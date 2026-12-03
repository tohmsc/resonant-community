import { describe, expect, it } from "vitest";
import { chordName, fitsCorner, keyName, keySpec } from "../components/Keys";
import { hotkeyInfo } from "../hotkeys";

// Every label Settings can send must land on the right physical key, or the
// keycaps (and the keyboard drawing) would point people at the wrong place.

describe("keySpec", () => {
  it("reads the legend's glyph-prefixed modifiers", () => {
    expect(keySpec("⌃ Control")).toEqual({ id: "control" });
    expect(keySpec("⇧ Shift")).toEqual({ id: "shift" });
    expect(keySpec("Space")).toEqual({ id: "space" });
  });

  it("reads every fn spelling", () => {
    for (const l of ["fn", "FN", "FN / Globe", "fn (Globe)", "Globe"]) expect(keySpec(l)).toEqual({ id: "fn" });
  });

  it("keeps the side of sided keys", () => {
    expect(keySpec("⌥R")).toEqual({ id: "option", side: "right" });
    expect(keySpec("Right Option")).toEqual({ id: "option", side: "right" });
    expect(keySpec("Left Opt")).toEqual({ id: "option", side: "left" });
    expect(keySpec("Right Cmd")).toEqual({ id: "command", side: "right" });
    expect(keySpec("Left Ctrl")).toEqual({ id: "control", side: "left" });
  });

  it("passes other keys through as text", () => {
    expect(keySpec("F5")).toEqual({ id: "other", text: "F5" });
    expect(keySpec("Return")).toEqual({ id: "other", text: "Return" });
  });
});

describe("keyName", () => {
  it("names keys per platform", () => {
    expect(keyName(keySpec("⌃ Control"), "mac")).toBe("Control");
    expect(keyName(keySpec("⌃ Control"), "pc")).toBe("Ctrl");
    expect(keyName(keySpec("⌥R"), "pc")).toBe("Right Alt");
  });
});

describe("fitsCorner", () => {
  it("draws only chords that live in the bottom-left corner", () => {
    expect(fitsCorner(["fn", "⌃ Control"])).toBe(true);
    expect(fitsCorner(["fn", "⌃ Control", "Space"])).toBe(true);
    expect(fitsCorner(["Left Option", "⌃ Control"])).toBe(true);
    expect(fitsCorner(["⌥R", "⌃ Control"])).toBe(false);
    expect(fitsCorner(["F5", "⌃ Control"])).toBe(false);
  });
});

describe("hotkeyInfo with real bridge values", () => {
  type Fields = Parameters<typeof hotkeyInfo>[0];
  const legend = (trigger: string) => [
    { id: "memo", action: "Memo", prefix: null, keys: [trigger, "⌃ Control"] },
    { id: "memo-lock", action: "Hands-free memo", prefix: null, keys: [trigger, "⌃ Control", "Space"] },
  ];

  it("keeps Right Option's side even though the legend sends it as \"Option\"", () => {
    // Swift: HotkeyTrigger.rightOption.shortName == "Option", displayName == "Right Option".
    const info = hotkeyInfo({ hotkeyTrigger: "rightOption", hotkeyTriggerLabel: "Right Option", hotkeyMode: "hold", hotkeyShortcutsLegend: legend("Option") } as Fields);
    expect(info.memoKeys).toEqual(["Right Option", "⌃ Control"]);
    expect(info.memoLockKeys).toEqual(["Right Option", "⌃ Control", "Space"]);
    expect(fitsCorner(info.memoLockKeys)).toBe(false);
  });

  it("turns the memo chord off when Control is a trigger", () => {
    const left = hotkeyInfo({ hotkeyTrigger: "custom:59", hotkeyTriggerLabel: "Left Control", hotkeyMode: "hold", hotkeyShortcutsLegend: legend("Left Ctrl") } as Fields);
    expect(left.memoAvailable).toBe(false);
    const alt = hotkeyInfo({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "FN / Globe", hotkeyMode: "hold", hotkeyAlternateTriggers: ["custom:62"] } as Fields);
    expect(alt.memoAvailable).toBe(false);
    expect(hotkeyInfo({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "FN / Globe", hotkeyMode: "hold" } as Fields).memoAvailable).toBe(true);
  });
});

describe("chordName", () => {
  it("names keys for captions and screen readers", () => {
    expect(chordName(["FN", "⌃ Control"], "mac")).toBe("fn and Control");
    expect(chordName(["fn", "⌃ Control", "Space"], "mac")).toBe("fn, Control and Space");
    expect(chordName(["Left Shift", "⌃ Control"], "mac")).toBe("Left Shift and Control");
  });
});
