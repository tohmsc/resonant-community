import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { call, onPush, type LiveMeeting, type MeetingEvent, type MeetingScreenScene, type MeetingsToday } from "./bridge";

// One source of meeting state for the pill, the side panel and the floating
// companion, so they never disagree.

export const SOON_MIN = 15;

export type EventStatus = "past" | "now" | "soon" | "later";

export function eventStatus(ev: MeetingEvent, now: number): EventStatus {
  const start = new Date(ev.start).getTime(), end = new Date(ev.end).getTime();
  if (now >= end) return "past";
  if (now >= start) return "now";
  return start - now <= SOON_MIN * 60_000 ? "soon" : "later";
}

const timeFormat = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" }); // follows the Mac's 12/24h setting
export const clock = (iso: string) => timeFormat.format(new Date(iso));
/** "h12" when the Mac shows AM/PM, so time columns can reserve the same width on every row. */
export const hourCycleClass = /h1[12]/.test(timeFormat.resolvedOptions().hourCycle ?? "") ? "h12" : "h24";
document.documentElement.classList.add(hourCycleClass);

const fmtSeconds = (total: number) => {
  const s = Math.max(0, Math.floor(total));
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60;
  const mm = String(m).padStart(h ? 2 : 1, "0"), ss = String(sec).padStart(2, "0");
  return h ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
};

/** A recording's clock: recorded time only. Frozen while paused; pauses never count. */
export function liveElapsed(live: LiveMeeting, now: number): string {
  if (live.paused && live.activeSeconds != null) return fmtSeconds(live.activeSeconds);
  const from = live.clockStartedAt ?? live.startedAt;
  return from ? elapsed(from, now) : "0:00";
}

export function elapsed(fromIso: string, now: number): string {
  const s = Math.max(0, Math.floor((now - new Date(fromIso).getTime()) / 1000));
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60;
  const mm = String(m).padStart(h ? 2 : 1, "0"), ss = String(sec).padStart(2, "0");
  return h ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
}

export function relative(ev: MeetingEvent, now: number): string {
  const start = new Date(ev.start).getTime(), end = new Date(ev.end).getTime();
  if (now >= start && now < end) return "now";
  const min = Math.round((start - now) / 60_000);
  if (min <= 0) return "now";
  if (min < 60) return `in ${min} min`;
  return clock(ev.start);
}

interface MeetingsValue {
  data: MeetingsToday | null;
  busy: boolean;
  actionError: string | null;
  clearActionError: () => void;
  now: number;
  recording: boolean;
  /** The meeting that matters right now: live recording, else now, else next. */
  focus: MeetingEvent | undefined;
  focusStatus: EventStatus | null;
  record: (eventId?: string, opts?: { forceNew?: boolean }) => Promise<void>;
  joinAndRecord: (eventId?: string, opts?: { forceNew?: boolean }) => Promise<void>;
  continueMeeting: (meetingId: string) => Promise<string | null>;
  stop: () => Promise<void>;
  dismiss: () => Promise<void>;
  join: (eventId: string) => void;
  /** Detected meeting, microphone only (in-person). */
  startRoom: () => Promise<void>;
  togglePause: () => Promise<void>;
  /** Cancel the stop that follows closing the meeting. */
  keepRecording: () => Promise<void>;
  bookmark: () => Promise<boolean>;
  captureScreenNow: (label?: string) => Promise<{ ok: boolean; scene: MeetingScreenScene | null; error?: string | null }>;
  setScreenCapturePaused: (paused: boolean) => Promise<{ ok: boolean; paused: boolean }>;
  selectMic: (uid: string | null) => Promise<void>;
  applyToday: (today: MeetingsToday) => void;
}

const Ctx = createContext<MeetingsValue | null>(null);

export function MeetingsProvider({ children }: { children: ReactNode }) {
  const [data, setData] = useState<MeetingsToday | null>(null);
  const [busy, setBusy] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);
  const errorTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  useEffect(() => () => { if (errorTimer.current != null) clearTimeout(errorTimer.current); }, []);
  const clearActionError = useCallback(() => {
    if (errorTimer.current != null) {
      clearTimeout(errorTimer.current);
      errorTimer.current = null;
    }
    setActionError(null);
  }, []);
  const reportActionError = useCallback((message: string) => {
    if (errorTimer.current != null) clearTimeout(errorTimer.current);
    setActionError(message);
    errorTimer.current = setTimeout(() => {
      errorTimer.current = null;
      setActionError(null);
    }, 6000);
  }, []);
  // Newest request wins: a refresh that started before Record/Stop and lands
  // after it must not put the old state back.
  const seq = useRef(0);
  const apply = useCallback((p: Promise<MeetingsToday>) => {
    const mine = ++seq.current;
    return p.then((d) => { if (mine === seq.current) setData(d); });
  }, []);
  const load = useCallback(() => apply(call("meetings.today")), [apply]);
  useEffect(() => {
    load();
    const id = setInterval(load, 60_000);
    const off = onPush((e) => { if (e.name === "meeting.changed") load(); });
    return () => { clearInterval(id); off(); };
  }, [load]);

  const live = data?.live;
  const recording = live?.phase === "recording" || live?.phase === "starting";
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => { const id = setInterval(() => setNow(Date.now()), recording ? 1000 : 30_000); return () => clearInterval(id); }, [recording]);

  const value = useMemo<MeetingsValue>(() => {
    const events = data?.events ?? [];
    const upcoming = events.filter((e) => eventStatus(e, now) !== "past");
    // While recording, the calendar occurrence being recorded, by id. Titles
    // repeat (two "Standup"s a day), so they never identify a meeting.
    const liveMatch = live?.eventId ? events.find((e) => e.id === live.eventId) : undefined;
    const focus = liveMatch ?? upcoming.find((e) => eventStatus(e, now) === "now") ?? upcoming[0];
    const act = async (fn: () => Promise<MeetingsToday>) => {
      clearActionError();
      setBusy(true);
      try { await apply(fn()); } finally { setBusy(false); }
    };
    return {
      data, busy, actionError, clearActionError, now, recording, focus,
      focusStatus: focus ? eventStatus(focus, now) : null,
      record: (eventId?: string, opts?: { forceNew?: boolean }) =>
        act(() => call("meetings.record", { ...(eventId ? { eventId } : {}), ...(opts?.forceNew ? { forceNew: true } : {}) })),
      joinAndRecord: (eventId?: string, opts?: { forceNew?: boolean }) =>
        act(() => call("meetings.joinAndRecord", { ...(eventId ? { eventId } : {}), ...(opts?.forceNew ? { forceNew: true } : {}) })),
      continueMeeting: async (meetingId: string) => {
        try {
          await act(() => call("meetings.continue", { meetingId }));
          return null;
        } catch (e) {
          const msg = e instanceof Error ? e.message : String(e);
          reportActionError(msg);
          return msg;
        }
      },
      stop: () => act(async () => { await notesDraft.flush(); return call("meetings.stop"); }),
      dismiss: () => act(() => call("meetings.dismiss")),
      join: (eventId: string) => { call("meetings.join", { eventId }); },
      startRoom: () => act(() => call("meetings.startRoom")),
      togglePause: () => act(() => call("meetings.pause")),
      keepRecording: () => act(() => call("meetings.keepRecording")),
      bookmark: () => call("meetings.bookmark").then((r) => r.ok, () => false),
      captureScreenNow: async (label?: string) => {
        const res = await call("meetings.captureScreenNow", label ? { label } : undefined);
        if (res.ok) await load();
        return res;
      },
      setScreenCapturePaused: async (paused: boolean) => {
        const res = await call("meetings.setScreenCapturePaused", { paused });
        await load();
        return res;
      },
      selectMic: (uid: string | null) => act(() => call("meetings.selectMic", { uid })),
      applyToday: (today: MeetingsToday) => {
        seq.current += 1;
        setData(today);
      },
    };
  }, [data, busy, actionError, clearActionError, reportActionError, now, recording, live?.eventId, apply, load]);

  return <Ctx.Provider value={value}>{children}</Ctx.Provider>;
}

// The last note edit not yet sent to Swift. Flushed when the editor unmounts
// (docking the panel) and before Stop, so a decision typed just before either
// isn't lost. Each write names its recording (startedAt) so a late write can't
// land in the next one.
let pendingNotes: { text: string; session: string | null; timer: ReturnType<typeof setTimeout> } | null = null;
export const notesDraft = {
  /** True while an edit typed here hasn't been sent yet. */
  get pending(): boolean { return pendingNotes !== null; },
  set(text: string, session: string | null) {
    if (pendingNotes) clearTimeout(pendingNotes.timer);
    pendingNotes = { text, session, timer: setTimeout(() => notesDraft.flush(), 400) };
  },
  flush(): Promise<unknown> {
    if (!pendingNotes) return Promise.resolve();
    const { text, session, timer } = pendingNotes;
    clearTimeout(timer);
    pendingNotes = null;
    return call("meetings.notes", { text, session }).catch(() => undefined);
  },
};

export function useOptionalMeetings(): MeetingsValue | null {
  return useContext(Ctx);
}

export function useMeetings(): MeetingsValue {
  const v = useContext(Ctx);
  if (!v) throw new Error("useMeetings outside MeetingsProvider");
  return v;
}

/** Seconds left before a closed meeting's recording stops, or null when no stop is pending. */
export function autoStopLeft(live: LiveMeeting | null | undefined, now: number): number | null {
  if (!live?.autoStopAt) return null;
  return Math.max(0, Math.ceil((new Date(live.autoStopAt).getTime() - now) / 1000));
}

/** Human-readable headline describing why a meeting auto-stop countdown started. */
export function autoStopHeadline(live: LiveMeeting | null | undefined): string {
  const app = live?.appName?.trim();
  switch (live?.autoStopReason) {
    case "tracked_app_audio_ended":
    case "tracked_app_audio_ended_farewell":
      return app ? `${app} audio ended` : "Call audio ended";
    case "alone_in_call":
      return "Everyone else left";
    case "continuous_silence":
    case "extended_silence":
      return "No speech for 15m";
    case "calendar_inactivity":
      return "Meeting time ended";
    case "strong_lifecycle_end":
    case "strong_lifecycle_end_farewell":
    case "window_gone":
    case "window_gone_farewell":
      return app ? `${app} ended` : "Call ended";
    default:
      return "Call ended";
  }
}
