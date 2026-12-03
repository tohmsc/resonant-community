import type { FullSettings, MeetingIndicatorStyle } from "../bridge";

/** One place a recording meeting can show itself. */
export interface MeetingIndicatorOption {
  id: MeetingIndicatorStyle;
  label: string;
  subtitle: string;
}

/** Every meeting indicator, in display order. The notch label is resolved by `meetingIndicatorOptions`. */
export const MEETING_INDICATOR_OPTIONS: readonly MeetingIndicatorOption[] = [
  { id: "screenEdge", label: "Screen Edge", subtitle: "Right edge tab · hover for time, mic, Stop" },
  { id: "notch", label: "Top Notch", subtitle: "Time and mic beside the notch" },
];

const STYLE_IDS = new Set<string>(MEETING_INDICATOR_OPTIONS.map((o) => o.id));

/** The options as shown on this Mac: without a camera notch the top style sits in the menu bar. */
export function meetingIndicatorOptions(hasHardwareNotch?: boolean): MeetingIndicatorOption[] {
  return MEETING_INDICATOR_OPTIONS.map((o) =>
    o.id === "notch" && hasHardwareNotch !== true
      ? { ...o, label: "Top Bar", subtitle: "Time and mic in the menu bar" }
      : { ...o },
  );
}

/** The chosen style; unknown or missing values (older app builds) mean the screen edge. */
export function resolvedMeetingIndicatorStyle(
  settings: Partial<Pick<FullSettings, "meetingIndicatorStyle">> | null | undefined,
): MeetingIndicatorStyle {
  const style = settings?.meetingIndicatorStyle;
  return typeof style === "string" && STYLE_IDS.has(style) ? style : "screenEdge";
}

/* 64×40 display wireframes, drawn like the dictation ones (same `di-*`
   tokens) so the museum's two wings read as one family. */
export function MeetingWireframe({ id, notch }: { id: MeetingIndicatorStyle; notch: boolean }) {
  return (
    <svg className="di-art" viewBox="0 0 64 40" aria-hidden="true" focusable="false">
      <rect className="di-screen" x="1.5" y="1.5" width="61" height="37" rx="3" />
      <path className="di-bar" d="M1.5 7V4.5a3 3 0 0 1 3-3h55a3 3 0 0 1 3 3V7z" />
      <line className="di-rule" x1="1.5" y1="7" x2="62.5" y2="7" />
      <rect className="di-dim" x="5" y="3.6" width="3" height="1.4" rx=".7" />
      <rect className="di-dim" x="10" y="3.6" width="6" height="1.4" rx=".7" />
      <rect className="di-dim" x="55" y="3.6" width="4" height="1.4" rx=".7" />

      {/* the call: a video grid in the front window */}
      <g className="di-win">
        <rect x="9" y="10.5" width="40" height="24" rx="2" />
        <line x1="9" y1="14.5" x2="49" y2="14.5" />
      </g>
      <rect className="di-dim" x="12" y="17" width="16" height="7.5" rx="1" />
      <rect className="di-dim" x="30" y="17" width="16" height="7.5" rx="1" />
      <rect className="di-dim" x="12" y="26" width="16" height="6" rx="1" />
      <rect className="di-dim" x="30" y="26" width="16" height="6" rx="1" />

      {id === "screenEdge" && (
        <path className="di-mark" d="M62.5 20.4h-3.4a2.6 2.6 0 0 0 0 5.2h3.4z" />
      )}
      {id === "notch" && (
        <>
          {/* ears either side of the notch, never below the menu bar */}
          <path className="di-mark" d={notch ? "M17 1.5h30v3.6a1.9 1.9 0 0 1-1.9 1.9H18.9A1.9 1.9 0 0 1 17 5.1z" : "M19 2.2h26a2.1 2.1 0 0 1 0 4.2H19a2.1 2.1 0 0 1 0-4.2z"} />
          <circle className="di-screen" cx="20.4" cy="4.2" r=".8" />
          <rect className="di-screen" x="40.6" y="3.6" width="4" height="1.2" rx=".6" />
        </>
      )}
    </svg>
  );
}
