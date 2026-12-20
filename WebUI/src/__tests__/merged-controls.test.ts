import { describe, expect, it } from "vitest";
import {
  afterMeetingPatch,
  afterMeetingPreset,
  helpImprovePatch,
  helpImproveState,
  keepAudioPatch,
  keepAudioState,
  meetingStartPatch,
  meetingStartPreset,
  writingStylePatch,
  writingStyleState,
  type AfterMeetingPreset,
  type MeetingStartPreset,
  type WritingStyle,
} from "../mergedControls";

// One control, several stored settings: every option writes an exact patch,
// reads back as itself, and anything else reads as "custom" (never overwritten
// until you pick an option).

describe("Meetings › Start", () => {
  const start = (join: boolean, autoStart: boolean, autoStop: boolean, hints = false) =>
    meetingStartPreset({ meetingJoinPromptEnabled: join, meetingAutoStartEnabled: autoStart, meetingAutoStopEnabled: autoStop, meetingUseCalendarHints: hints } as never);

  it("writes exact patches for Ask, Automatically and Off", () => {
    expect(meetingStartPatch("ask")).toEqual({ meetingJoinPromptEnabled: true, meetingAutoStartEnabled: false, meetingAutoStopEnabled: true, meetingUseCalendarHints: true });
    expect(meetingStartPatch("auto")).toEqual({ meetingJoinPromptEnabled: true, meetingAutoStartEnabled: true, meetingAutoStopEnabled: true, meetingUseCalendarHints: true });
    expect(meetingStartPatch("off")).toEqual({ meetingJoinPromptEnabled: false, meetingAutoStartEnabled: false, meetingAutoStopEnabled: false, meetingUseCalendarHints: false });
  });

  it.each(["ask", "auto", "off"] as MeetingStartPreset[])("reads %s back after writing it", (id) => {
    expect(meetingStartPreset(meetingStartPatch(id) as never)).toBe(id);
  });

  it("reads the app's defaults (prompt, auto-start, auto-stop on; hints off) as Automatically", () => {
    expect(start(true, true, true, false)).toBe("auto");
    expect(start(true, false, true, false)).toBe("ask");
  });

  it("keeps anything else as Custom", () => {
    expect(start(true, true, false)).toBe("custom");
    expect(start(false, true, true)).toBe("custom");
    expect(start(false, false, true)).toBe("custom");
    expect(start(true, false, false)).toBe("custom");
    expect(meetingStartPreset(null)).toBeNull();
  });
});

describe("Meetings › After a meeting", () => {
  const after = (notes: boolean, floating: boolean) =>
    afterMeetingPreset({ meetingAutoOpenEnhancedNotes: notes, meetingAutoOpenFloatingNotes: floating } as never);

  it("writes exact patches and reads them back", () => {
    expect(afterMeetingPatch("open")).toEqual({ meetingAutoOpenEnhancedNotes: true, meetingAutoOpenFloatingNotes: false });
    expect(afterMeetingPatch("nothing")).toEqual({ meetingAutoOpenEnhancedNotes: false, meetingAutoOpenFloatingNotes: false });
    for (const id of ["open", "nothing"] as AfterMeetingPreset[]) expect(afterMeetingPreset(afterMeetingPatch(id) as never)).toBe(id);
  });

  it("reads the app's defaults (notes on, floating off) as Open notes, and floating notes as Custom", () => {
    expect(after(true, false)).toBe("open");
    expect(after(false, false)).toBe("nothing");
    expect(after(true, true)).toBe("custom");
    expect(after(false, true)).toBe("custom");
    expect(afterMeetingPreset(undefined)).toBeNull();
  });
});

describe("Privacy › Keep audio recordings", () => {
  it("writes both keys together", () => {
    expect(keepAudioPatch("on")).toEqual({ saveAudioEnabled: true, meetingSaveAudio: true });
    expect(keepAudioPatch("off")).toEqual({ saveAudioEnabled: false, meetingSaveAudio: false });
  });

  it("reads matching keys as On/Off and mismatched as Custom", () => {
    expect(keepAudioState({ saveAudioEnabled: true, meetingSaveAudio: true } as never)).toBe("on");
    expect(keepAudioState({ saveAudioEnabled: false, meetingSaveAudio: false } as never)).toBe("off");
    expect(keepAudioState({ saveAudioEnabled: true, meetingSaveAudio: false } as never)).toBe("custom");
    expect(keepAudioState({ saveAudioEnabled: false, meetingSaveAudio: true } as never)).toBe("custom");
    expect(keepAudioState(null)).toBeNull();
  });
});

describe("Privacy › Help improve Resonant", () => {
  it("writes analytics and crash diagnostics together", () => {
    expect(helpImprovePatch("on")).toEqual({ analyticsEnabled: true, crashDiagnosticsEnabled: true });
    expect(helpImprovePatch("off")).toEqual({ analyticsEnabled: false, crashDiagnosticsEnabled: false });
  });

  it("reads On/Off/Custom, and Off whenever HIPAA Mode is on", () => {
    expect(helpImproveState({ analyticsEnabled: true, crashDiagnosticsEnabled: true, hipaaMode: false } as never)).toBe("on");
    expect(helpImproveState({ analyticsEnabled: false, crashDiagnosticsEnabled: false, hipaaMode: false } as never)).toBe("off");
    expect(helpImproveState({ analyticsEnabled: true, crashDiagnosticsEnabled: false, hipaaMode: false } as never)).toBe("custom");
    expect(helpImproveState({ analyticsEnabled: false, crashDiagnosticsEnabled: true, hipaaMode: false } as never)).toBe("custom");
    expect(helpImproveState({ analyticsEnabled: true, crashDiagnosticsEnabled: true, hipaaMode: true } as never)).toBe("off");
    // Older builds may omit analyticsEnabled: it defaults to on.
    expect(helpImproveState({ crashDiagnosticsEnabled: true } as never)).toBe("on");
  });
});

describe("Dictation › Writing style", () => {
  it("writes one style to messages, email and everything else", () => {
    expect(writingStylePatch("polished")).toEqual({ polishLevelChat: "polished", polishLevelEmail: "polished", polishLevelOther: "polished" });
    for (const id of ["verbatim", "clean", "polished"] as WritingStyle[]) expect(writingStyleState(writingStylePatch(id) as never)).toBe(id);
  });

  it("reads different per-app styles, or unknown values, as Custom", () => {
    expect(writingStyleState({ polishLevelChat: "clean", polishLevelEmail: "polished", polishLevelOther: "clean" } as never)).toBe("custom");
    expect(writingStyleState({ polishLevelChat: "extreme", polishLevelEmail: "extreme", polishLevelOther: "extreme" } as never)).toBe("custom");
    expect(writingStyleState(null)).toBeNull();
  });

  it("treats conflicting enabled app polish overrides as Custom and reconciles them when setting a global style", () => {
    const rules = [
      {
        id: "app-slack",
        scope: "app" as const,
        appMatch: "Slack",
        label: "Slack",
        polishLevel: "polished" as const,
        openingCase: "lowercase" as const,
        trailingPeriod: "omit" as const,
        autoBullets: "default" as const,
        instruction: "Keep punchy",
        enabled: true,
      },
      {
        id: "app-disabled",
        scope: "app" as const,
        appMatch: "Discord",
        label: "Discord",
        polishLevel: "polished" as const,
        openingCase: "default" as const,
        trailingPeriod: "default" as const,
        autoBullets: "default" as const,
        instruction: "",
        enabled: false,
      },
    ];
    expect(
      writingStyleState({
        polishLevelChat: "verbatim",
        polishLevelEmail: "verbatim",
        polishLevelOther: "verbatim",
        writingStyleRules: rules,
      }),
    ).toBe("custom");

    // Disabled app overrides do not make the global style Custom.
    expect(
      writingStyleState({
        polishLevelChat: "verbatim",
        polishLevelEmail: "verbatim",
        polishLevelOther: "verbatim",
        writingStyleRules: [rules[1]],
      }),
    ).toBe("verbatim");

    const reconciled = writingStylePatch("verbatim", rules);
    expect(reconciled).toMatchObject({
      polishLevelChat: "verbatim",
      polishLevelEmail: "verbatim",
      polishLevelOther: "verbatim",
    });
    expect(reconciled.writingStyleRules).toEqual([
      { ...rules[0], polishLevel: null },
      rules[1],
    ]);
  });
});
