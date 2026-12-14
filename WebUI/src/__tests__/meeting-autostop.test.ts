import { describe, expect, it } from "vitest";
import type { LiveMeeting } from "../bridge";
import { autoStopHeadline, autoStopLeft } from "../meetings";

function liveMeeting(overrides: Partial<LiveMeeting> = {}): LiveMeeting {
  return {
    phase: "recording",
    title: "Weekly sync",
    appName: "Zoom",
    startedAt: "2026-12-07T10:00:00Z",
    status: null,
    audioHealth: null,
    error: null,
    micName: null,
    systemAudio: true,
    notes: "",
    paused: false,
    ...overrides,
  };
}

describe("autoStopHeadline and autoStopLeft", () => {
  it("formats reason-aware headlines across macOS and Windows stop reasons", () => {
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "tracked_app_audio_ended", appName: "Zoom" }))).toBe("Zoom audio ended");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "tracked_app_audio_ended_farewell", appName: "Zoom" }))).toBe("Zoom audio ended");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "tracked_app_audio_ended", appName: null }))).toBe("Call audio ended");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "alone_in_call", appName: "Google Meet" }))).toBe("Everyone else left");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "continuous_silence" }))).toBe("No speech for 15m");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "extended_silence" }))).toBe("No speech for 15m");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "calendar_inactivity" }))).toBe("Meeting time ended");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "strong_lifecycle_end", appName: "Google Meet" }))).toBe("Google Meet ended");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "strong_lifecycle_end_farewell", appName: "Google Meet" }))).toBe("Google Meet ended");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "window_gone", appName: "Microsoft Teams" }))).toBe("Microsoft Teams ended");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: "window_gone_farewell", appName: "Microsoft Teams" }))).toBe("Microsoft Teams ended");
    expect(autoStopHeadline(liveMeeting({ autoStopReason: null }))).toBe("Call ended");
  });

  it("computes remaining countdown seconds safely", () => {
    const now = Date.parse("2026-12-07T10:05:00.000Z");
    expect(autoStopLeft(liveMeeting({ autoStopAt: "2026-12-07T10:05:29.100Z" }), now)).toBe(30);
    expect(autoStopLeft(liveMeeting({ autoStopAt: "2026-12-07T10:04:50.000Z" }), now)).toBe(0);
    expect(autoStopLeft(liveMeeting({ autoStopAt: null }), now)).toBeNull();
  });
});
