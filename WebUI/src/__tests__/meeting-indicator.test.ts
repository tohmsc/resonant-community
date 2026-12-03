import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  MEETING_INDICATOR_OPTIONS,
  meetingIndicatorOptions,
  resolvedMeetingIndicatorStyle,
} from "../screens/MeetingIndicatorPicker";
import { MIC_LABEL_LENGTH, micDescription, shortMicName, truncateLabel } from "../micLabel";
import type { FullSettings, MeetingIndicatorStyle } from "../bridge";

// Settings › Meetings › Recording indicator, and the short microphone label
// the meeting indicators show (mirrors MeetingIndicatorLabel in Swift).

describe("shortMicName", () => {
  it("drops words that say nothing next to a mic glyph", () => {
    expect(shortMicName("MacBook Pro Microphone")).toBe("MacBook Pro");
    expect(shortMicName("External Microphone")).toBe("External Mic");
    expect(shortMicName("Elgato Wave:3 Mic")).toBe("Elgato Wave:3");
    expect(shortMicName("  Elgato Wave:3   Microphone Array ")).toBe("Elgato Wave:3");
    expect(shortMicName("Built-in Microphone (Built-in)")).toBe("Built-in Mic");
    expect(shortMicName("USB Microphone Array")).toBe("USB Mic");
    expect(shortMicName("Shure MV7+ (2)")).toBe("Shure MV7+");
  });

  it("drops an owner's name on the first word", () => {
    expect(shortMicName("Tobias’s AirPods Pro")).toBe("AirPods Pro");
    expect(shortMicName("Tobias's AirPods Pro")).toBe("AirPods Pro");
    expect(shortMicName("Tim’s iPhone Microphone")).toBe("iPhone");
  });

  it("never strips a name down to nothing", () => {
    expect(shortMicName("Microphone")).toBe("Microphone");
    expect(shortMicName("(USB)")).toBe("(USB)");
    expect(shortMicName("  Mic  ")).toBe("Mic");
  });

  it("is null for a missing or blank name", () => {
    expect(shortMicName(null)).toBeNull();
    expect(shortMicName(undefined)).toBeNull();
    expect(shortMicName("   ")).toBeNull();
  });

  it("keeps labels within the length, at a word break when close", () => {
    expect(shortMicName("Logitech BRIO 4K Stream Edition")).toBe("Logitech BRIO…");
    expect(shortMicName("ZoomAudioDevice")).toBe("ZoomAudioDevi…");
    expect(shortMicName("Shure MV7+")).toBe("Shure MV7+");
    for (const name of ["Logitech BRIO 4K Stream Edition", "Jabra Evolve2 85 Headset", "A very long mic name indeed"]) {
      expect([...shortMicName(name)!].length).toBeLessThanOrEqual(MIC_LABEL_LENGTH);
    }
    expect(shortMicName("Jabra Evolve2 85 Headset", 11)).toBe("Jabra…");
  });
});

describe("truncateLabel", () => {
  it("leaves short text alone and ends long text with an ellipsis", () => {
    expect(truncateLabel("AirPods", 14)).toBe("AirPods");
    expect(truncateLabel("abcdefghij", 5)).toBe("abcd…");
    expect(truncateLabel("Studio, Display", 9)).toBe("Studio…");
  });
});

describe("micDescription", () => {
  it("says whether the call's audio is recorded too", () => {
    expect(micDescription("AirPods Pro", true)).toBe("AirPods Pro and system audio");
    expect(micDescription("AirPods Pro", false)).toBe("AirPods Pro only");
    expect(micDescription("AirPods Pro", undefined)).toBe("AirPods Pro");
    expect(micDescription(null, true)).toBe("System audio");
    expect(micDescription(null, false)).toBeNull();
  });
});

describe("meeting indicator options", () => {
  it("offers the screen edge first, then the notch", () => {
    expect(MEETING_INDICATOR_OPTIONS.map((o) => o.id)).toEqual(["screenEdge", "notch"]);
  });

  it("names the top style after the display's notch", () => {
    expect(meetingIndicatorOptions(true)[1].label).toBe("Top Notch");
    expect(meetingIndicatorOptions(false)[1].label).toBe("Top Bar");
    expect(meetingIndicatorOptions(undefined)[1].label).toBe("Top Bar");
    expect(meetingIndicatorOptions(false)[0]).toEqual(MEETING_INDICATOR_OPTIONS[0]);
  });

  it("falls back to the screen edge for missing or unknown styles", () => {
    expect(resolvedMeetingIndicatorStyle(null)).toBe("screenEdge");
    expect(resolvedMeetingIndicatorStyle({})).toBe("screenEdge");
    expect(resolvedMeetingIndicatorStyle({ meetingIndicatorStyle: "hologram" as MeetingIndicatorStyle })).toBe("screenEdge");
    expect(resolvedMeetingIndicatorStyle({ meetingIndicatorStyle: "notch" })).toBe("notch");
  });
});

describe("mock bridge round-trips the meeting indicator", () => {
  let mock: (method: string, params: unknown) => Promise<unknown>;
  beforeEach(async () => {
    vi.resetModules();
    ({ mock } = await import("../mockBridge"));
  });

  it("defaults to the screen edge and saves a choice", async () => {
    expect(((await mock("settings.full", undefined)) as FullSettings).meetingIndicatorStyle).toBe("screenEdge");
    const next = (await mock("settings.update", { patch: { meetingIndicatorStyle: "notch" } })) as FullSettings;
    expect(next.meetingIndicatorStyle).toBe("notch");
    expect(((await mock("settings.full", undefined)) as FullSettings).meetingIndicatorStyle).toBe("notch");
  });
});
