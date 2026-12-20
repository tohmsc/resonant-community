import type { FullSettings, WritingStyleRule } from "./bridge";

// One visible control, several stored settings. Each merged control reads the
// stored keys into one choice, or "custom" when they match no option (so a
// value set elsewhere, by Swift or an older build, is shown honestly and kept
// until you pick an option), and writes one exact `settings.update` patch.
// Pure functions; Settings pages and tests share them.

export type Custom = "custom";
type Patch = Record<string, boolean | string>;
export type WritingStylePatch = {
  polishLevelChat: WritingStyle;
  polishLevelEmail: WritingStyle;
  polishLevelOther: WritingStyle;
  writingStyleRules?: WritingStyleRule[];
};

// ── Meetings › Start ───────────────────────────────────────────────────────

export type MeetingStartPreset = "ask" | "auto" | "off";

export const MEETING_START_OPTIONS: readonly { id: MeetingStartPreset; label: string }[] = [
  { id: "ask", label: "Ask" },
  { id: "auto", label: "Automatically" },
  { id: "off", label: "Off" },
];

/** Join prompt, auto-start and auto-stop decide the preset; calendar hints follow it
 *  (on whenever Resonant looks for meetings, off with Off) but don't decide it, so
 *  the app's defaults (prompt, auto-start, auto-stop on; hints off) read as "Automatically". */
const MEETING_START: Record<MeetingStartPreset, { meetingJoinPromptEnabled: boolean; meetingAutoStartEnabled: boolean; meetingAutoStopEnabled: boolean; meetingUseCalendarHints: boolean }> = {
  ask: { meetingJoinPromptEnabled: true, meetingAutoStartEnabled: false, meetingAutoStopEnabled: true, meetingUseCalendarHints: true },
  auto: { meetingJoinPromptEnabled: true, meetingAutoStartEnabled: true, meetingAutoStopEnabled: true, meetingUseCalendarHints: true },
  off: { meetingJoinPromptEnabled: false, meetingAutoStartEnabled: false, meetingAutoStopEnabled: false, meetingUseCalendarHints: false },
};

type MeetingStartKeys = Pick<FullSettings, "meetingJoinPromptEnabled" | "meetingAutoStartEnabled" | "meetingAutoStopEnabled">;

export function meetingStartPreset(s: MeetingStartKeys | null | undefined): MeetingStartPreset | Custom | null {
  if (!s) return null;
  for (const id of ["ask", "auto", "off"] as const) {
    const p = MEETING_START[id];
    if (
      Boolean(s.meetingJoinPromptEnabled) === p.meetingJoinPromptEnabled
      && Boolean(s.meetingAutoStartEnabled) === p.meetingAutoStartEnabled
      && Boolean(s.meetingAutoStopEnabled) === p.meetingAutoStopEnabled
    ) return id;
  }
  return "custom";
}

export const meetingStartPatch = (preset: MeetingStartPreset): Patch => ({ ...MEETING_START[preset] });

// ── Meetings › After a meeting ─────────────────────────────────────────────

export type AfterMeetingPreset = "open" | "nothing";

export const AFTER_MEETING_OPTIONS: readonly { id: AfterMeetingPreset; label: string }[] = [
  { id: "open", label: "Open notes" },
  { id: "nothing", label: "Do nothing" },
];

const AFTER_MEETING: Record<AfterMeetingPreset, { meetingAutoOpenEnhancedNotes: boolean; meetingAutoOpenFloatingNotes: boolean }> = {
  open: { meetingAutoOpenEnhancedNotes: true, meetingAutoOpenFloatingNotes: false },
  nothing: { meetingAutoOpenEnhancedNotes: false, meetingAutoOpenFloatingNotes: false },
};

type AfterMeetingKeys = Pick<FullSettings, "meetingAutoOpenEnhancedNotes" | "meetingAutoOpenFloatingNotes">;

export function afterMeetingPreset(s: AfterMeetingKeys | null | undefined): AfterMeetingPreset | Custom | null {
  if (!s) return null;
  for (const id of ["open", "nothing"] as const) {
    const p = AFTER_MEETING[id];
    if (Boolean(s.meetingAutoOpenEnhancedNotes) === p.meetingAutoOpenEnhancedNotes && Boolean(s.meetingAutoOpenFloatingNotes) === p.meetingAutoOpenFloatingNotes) return id;
  }
  return "custom";
}

export const afterMeetingPatch = (preset: AfterMeetingPreset): Patch => ({ ...AFTER_MEETING[preset] });

// ── Privacy › Keep audio recordings ────────────────────────────────────────

export type OnOff = "on" | "off";

export const ON_OFF_OPTIONS: readonly { id: OnOff; label: string }[] = [
  { id: "on", label: "On" },
  { id: "off", label: "Off" },
];

type AudioKeys = Pick<FullSettings, "saveAudioEnabled" | "meetingSaveAudio">;

/** Dictations and memos (`saveAudioEnabled`) and meetings (`meetingSaveAudio`) together. */
export function keepAudioState(s: AudioKeys | null | undefined): OnOff | Custom | null {
  if (!s) return null;
  const a = Boolean(s.saveAudioEnabled);
  const b = Boolean(s.meetingSaveAudio);
  return a === b ? (a ? "on" : "off") : "custom";
}

export const keepAudioPatch = (v: OnOff): Patch => ({ saveAudioEnabled: v === "on", meetingSaveAudio: v === "on" });

// ── Privacy › Help improve Resonant ────────────────────────────────────────

type ShareKeys = Pick<FullSettings, "analyticsEnabled" | "crashDiagnosticsEnabled" | "hipaaMode">;

/** Anonymous usage analytics and crash diagnostics together. HIPAA Mode forces both off. */
export function helpImproveState(s: ShareKeys | null | undefined): OnOff | Custom | null {
  if (!s) return null;
  if (s.hipaaMode) return "off";
  const a = s.analyticsEnabled !== false;
  const c = Boolean(s.crashDiagnosticsEnabled);
  return a === c ? (a ? "on" : "off") : "custom";
}

export const helpImprovePatch = (v: OnOff): Patch => ({ analyticsEnabled: v === "on", crashDiagnosticsEnabled: v === "on" });

// ── Dictation › Writing style ──────────────────────────────────────────────

export type WritingStyle = "verbatim" | "clean" | "polished";

export const WRITING_STYLE_OPTIONS: readonly { id: WritingStyle; label: string }[] = [
  { id: "verbatim", label: "Verbatim" },
  { id: "clean", label: "Clean" },
  { id: "polished", label: "Polish" },
];

type PolishKeys = Pick<FullSettings, "polishLevelChat" | "polishLevelEmail" | "polishLevelOther" | "writingStyleRules">;

const hasConflictingAppPolish = (rules: WritingStyleRule[] | undefined, target: string): boolean =>
  (rules ?? []).some((r) => r.enabled && r.scope === "app" && Boolean(r.polishLevel) && r.polishLevel !== target);

/** Messages, email and everything else (plus enabled app overrides) share one style; differences read as Custom. */
export function writingStyleState(s: PolishKeys | null | undefined): WritingStyle | Custom | null {
  if (!s) return null;
  const vals = [s.polishLevelChat, s.polishLevelEmail, s.polishLevelOther];
  const first = vals[0];
  if (!first || !vals.every((v) => v === first) || !WRITING_STYLE_OPTIONS.some((o) => o.id === first)) {
    return "custom";
  }
  return hasConflictingAppPolish(s.writingStyleRules, first) ? "custom" : (first as WritingStyle);
}

export function writingStylePatch(v: WritingStyle, rules?: WritingStyleRule[]): WritingStylePatch {
  const base: WritingStylePatch = { polishLevelChat: v, polishLevelEmail: v, polishLevelOther: v };
  if (rules?.some((r) => r.enabled && r.scope === "app" && Boolean(r.polishLevel))) {
    base.writingStyleRules = rules.map((r) =>
      r.enabled && r.scope === "app" && r.polishLevel ? { ...r, polishLevel: null } : r,
    );
  }
  return base;
}
