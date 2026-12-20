import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { call, onPush, type LiveMeeting, type MeetingEvent, type MeetingScreenScene, type MeetingsToday } from "./bridge";
import { useSurfaceVisible } from "./visibility";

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
  snapshotSeq: number;
  requestRefresh: () => number;
  busy: boolean;
  actionError: string | null;
  clearActionError: () => void;
  statusNow: number;
  recording: boolean;
  /** The meeting that matters right now: live recording, else now, else next. */
  focus: MeetingEvent | undefined;
  focusStatus: EventStatus | null;
  record: (eventId?: string, opts?: { forceNew?: boolean }) => Promise<void>;
  joinAndRecord: (eventId?: string, opts?: { forceNew?: boolean }) => Promise<void>;
  continueMeeting: (meetingId: string) => Promise<string | null>;
  stop: () => Promise<void>;
  dismiss: () => Promise<MeetingsToday | undefined>;
  dismissEvent: (eventId: string) => Promise<MeetingsToday | undefined>;
  setEventHidden: (eventId: string, hidden: boolean) => Promise<void>;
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
const NowCtx = createContext<number>(Date.now());

export function MeetingsProvider({ children }: { children: ReactNode }) {
  const visible = useSurfaceVisible();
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
  const lastLoadedAt = useRef(0);
  useEffect(() => {
    const listener = (text: string, session: string | null) => {
      setData((prev) => patchLiveNotes(prev, text, session));
    };
    const errListener = (err: string | null) => {
      if (err) reportActionError(err);
      else clearActionError();
    };
    notesListeners.add(listener);
    notesErrorListeners.add(errListener);
    return () => {
      notesListeners.delete(listener);
      notesErrorListeners.delete(errListener);
    };
  }, [clearActionError, reportActionError]);
  const [snapshotSeq, setSnapshotSeq] = useState(0);
  const apply = useCallback((p: Promise<MeetingsToday>): Promise<MeetingsToday | undefined> => {
    const mine = ++seq.current;
    const ackedAtStart = ackedNotesRev;
    return p.then((d) => {
      if (mine !== seq.current) return undefined;
      lastLoadedAt.current = Date.now();
      setData(applyPendingNotesOverlay(d, ackedAtStart));
      setSnapshotSeq(mine);
      return d;
    });
  }, []);
  const load = useCallback(() => apply(call("meetings.today")), [apply]);
  const requestRefresh = useCallback(() => {
    void load().catch(() => undefined);
    return seq.current;
  }, [load]);
  useEffect(() => {
    if (lastLoadedAt.current === 0) {
      lastLoadedAt.current = 1;
      void load();
    } else if (visible && Date.now() - lastLoadedAt.current > 30_000) {
      void load();
    }
    const off = onPush((e) => { if (e.name === "meeting.changed") void load(); });
    if (!visible) return off;
    const id = setInterval(() => { void load(); }, 60_000);
    return () => { clearInterval(id); off(); };
  }, [load, visible]);

  const live = data?.live;
  const recording = live?.phase === "recording" || live?.phase === "starting";
  const [now, setNow] = useState(() => Date.now());
  const [statusNow, setStatusNow] = useState(() => Date.now());
  useEffect(() => {
    if (!visible) return;
    const initialId = setTimeout(() => {
      const current = Date.now();
      setNow(current);
      setStatusNow(current);
    }, 0);
    const id = setInterval(() => {
      const ts = Date.now();
      setNow(ts);
      setStatusNow((prev) => (ts - prev >= 30_000 ? ts : prev));
    }, recording ? 1000 : 30_000);
    return () => {
      clearTimeout(initialId);
      clearInterval(id);
    };
  }, [recording, visible]);

  const value = useMemo<MeetingsValue>(() => {
    const events = data?.events ?? [];
    const upcoming = events.filter((e) => eventStatus(e, statusNow) !== "past");
    // While recording, the calendar occurrence being recorded, by id. Titles
    // repeat (two "Standup"s a day), so they never identify a meeting.
    const liveMatch = live?.eventId ? events.find((e) => e.id === live.eventId) : undefined;
    const focus = liveMatch ?? upcoming.find((e) => eventStatus(e, statusNow) === "now") ?? upcoming[0];
    const act = async (fn: () => Promise<MeetingsToday>): Promise<MeetingsToday | undefined> => {
      clearActionError();
      setBusy(true);
      try { return await apply(fn()); } finally { setBusy(false); }
    };
    return {
      data, snapshotSeq, requestRefresh, busy, actionError, clearActionError, statusNow, recording, focus,
      focusStatus: focus ? eventStatus(focus, statusNow) : null,
      record: async (eventId?: string, opts?: { forceNew?: boolean }) => {
        await act(() => call("meetings.record", { ...(eventId ? { eventId } : {}), ...(opts?.forceNew ? { forceNew: true } : {}) }));
      },
      joinAndRecord: async (eventId?: string, opts?: { forceNew?: boolean }) => {
        await act(() => call("meetings.joinAndRecord", { ...(eventId ? { eventId } : {}), ...(opts?.forceNew ? { forceNew: true } : {}) }));
      },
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
      stop: async () => {
        clearActionError();
        setBusy(true);
        const session = live?.startedAt ?? null;
        try {
          const flushed = await notesDraft.flush({ session });
          if (!flushed.ok) {
            reportActionError(flushed.error ?? "Couldn't save your live notes. Try again before stopping.");
            return;
          }
          await apply(call("meetings.stop"));
        } finally {
          setBusy(false);
        }
      },
      dismiss: () => act(() => call("meetings.dismiss")),
      dismissEvent: (eventId: string) => act(() => call("meetings.dismiss", { eventId })),
      setEventHidden: async (eventId: string, hidden: boolean) => {
        await apply(call("meetings.setEventHidden", { eventId, hidden }));
      },
      join: (eventId: string) => { call("meetings.join", { eventId }); },
      startRoom: async () => { await act(() => call("meetings.startRoom")); },
      togglePause: async () => { await act(() => call("meetings.pause")); },
      keepRecording: async () => { await act(() => call("meetings.keepRecording")); },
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
      selectMic: async (uid: string | null) => { await act(() => call("meetings.selectMic", { uid })); },
      applyToday: (today: MeetingsToday) => {
        const mine = ++seq.current;
        lastLoadedAt.current = Date.now();
        setData(today);
        setSnapshotSeq(mine);
      },
    };
  }, [data, snapshotSeq, requestRefresh, busy, actionError, clearActionError, reportActionError, statusNow, recording, live?.eventId, live?.startedAt, apply, load]);

  return <Ctx.Provider value={value}><NowCtx.Provider value={now}>{children}</NowCtx.Provider></Ctx.Provider>;
}

// The last note edit not yet sent to Swift, plus any in-flight/queued write.
// Flushed when the editor unmounts (docking the panel) and before Stop, so a
// decision typed or blurred just before either isn't lost or overtaken. Each write
// names its recording (startedAt) so a late write can't land in the next one.
type NoteSnapshot = { text: string; session: string | null; rev: number };
export type NotesFlushResult = { ok: boolean; error: string | null };
type NoteWriteOutcome = { ok: boolean; error: string | null };
let pendingNotes: { text: string; session: string | null; timer: ReturnType<typeof setTimeout> } | null = null;
let notesRev = 0;
let ackedNotesRev = 0;
let notesEpoch = 0;
let lastKnownNotes: NoteSnapshot | null = null;
let queuedWrite: NoteSnapshot | null = null;
let failedWrite: NoteSnapshot | null = null;
let orphanedFailedDrafts: NoteSnapshot[] = [];
let lastNoteError: string | null = null;
let inFlightFlush: Promise<void> | null = null;
const notesListeners = new Set<(text: string, session: string | null) => void>();
const notesErrorListeners = new Set<(error: string | null) => void>();

function sessionsDiffer(a: string | null, b: string | null): boolean {
  return a !== null && b !== null && a !== b;
}

function recordOrphanedDraft(draft: NoteSnapshot) {
  if (!draft.text.trim()) return;
  orphanedFailedDrafts = [
    ...orphanedFailedDrafts.filter((item) => item.session !== draft.session),
    draft,
  ];
}

function archiveMismatchedFailedWrite(targetSession: string | null) {
  if (!failedWrite || !sessionsDiffer(failedWrite.session, targetSession)) return;
  recordOrphanedDraft(failedWrite);
  failedWrite = null;
  if (lastNoteError !== null) {
    notifyNoteError(null);
  }
}

function archiveMismatchedPendingWork(targetSession: string | null) {
  archiveMismatchedFailedWrite(targetSession);
  if (pendingNotes && sessionsDiffer(pendingNotes.session, targetSession)) {
    clearTimeout(pendingNotes.timer);
    recordOrphanedDraft({
      text: pendingNotes.text,
      session: pendingNotes.session,
      rev: lastKnownNotes?.session === pendingNotes.session ? lastKnownNotes.rev : notesRev + 1,
    });
    pendingNotes = null;
  }
  if (queuedWrite && sessionsDiffer(queuedWrite.session, targetSession)) {
    recordOrphanedDraft(queuedWrite);
    queuedWrite = null;
  }
}

function notifyNoteError(error: string | null) {
  lastNoteError = error;
  notesErrorListeners.forEach((listener) => listener(error));
}

function isNotesWritePending(): boolean {
  return pendingNotes !== null || queuedWrite !== null || inFlightFlush !== null || failedWrite !== null;
}

function liveSessionMatches(live: LiveMeeting | null | undefined, session: string | null): live is LiveMeeting {
  if (!live) return false;
  if (live.phase !== "recording" && live.phase !== "starting") return false;
  if (session === null || live.startedAt === null) return true;
  return live.startedAt === session;
}

function patchLiveNotes(prev: MeetingsToday | null, text: string, session: string | null): MeetingsToday | null {
  if (!prev || !liveSessionMatches(prev.live, session) || prev.live.notes === text) return prev;
  return { ...prev, live: { ...prev.live, notes: text } };
}

function applyPendingNotesOverlay(d: MeetingsToday, ackedAtStart: number): MeetingsToday {
  const live = d.live;
  if (live && (live.phase === "recording" || live.phase === "starting") && live.startedAt) {
    archiveMismatchedFailedWrite(live.startedAt);
  }
  const snapshot = lastKnownNotes;
  if (!snapshot) return d;
  if (snapshot.rev <= ackedAtStart && !isNotesWritePending()) {
    lastKnownNotes = null;
    return d;
  }
  if (!liveSessionMatches(live, snapshot.session)) return d;
  return live.notes === snapshot.text ? d : { ...d, live: { ...live, notes: snapshot.text } };
}

function notifyNotesChanged(text: string, session: string | null) {
  notesRev += 1;
  lastKnownNotes = { text, session, rev: notesRev };
  notesListeners.forEach((listener) => listener(text, session));
}

function enqueuePendingNoteWrite() {
  if (!pendingNotes) return;
  const { text, session, timer } = pendingNotes;
  clearTimeout(timer);
  pendingNotes = null;
  if (!lastKnownNotes || lastKnownNotes.text !== text || lastKnownNotes.session !== session) {
    notifyNotesChanged(text, session);
  }
  if (lastKnownNotes) queuedWrite = lastKnownNotes;
}

async function executeNoteRpc(write: NoteSnapshot): Promise<NoteWriteOutcome> {
  try {
    const res = await call("meetings.notes", { text: write.text, session: write.session });
    return res.ok
      ? { ok: true, error: null }
      : { ok: false, error: "Couldn't save your live notes. Try again before stopping." };
  } catch (err: unknown) {
    const msg = err instanceof Error ? err.message : String(err);
    return {
      ok: false,
      error: msg.trim() || "Couldn't save your live notes. Try again before stopping.",
    };
  }
}

async function sendNoteWrite(write: NoteSnapshot, myEpoch: number): Promise<void> {
  const outcome = await executeNoteRpc(write);
  if (myEpoch !== notesEpoch) return;
  if (outcome.ok) {
    ackedNotesRev = Math.max(ackedNotesRev, write.rev);
    if (failedWrite && failedWrite.rev <= write.rev) {
      failedWrite = null;
    }
    if (!failedWrite && lastNoteError !== null) {
      notifyNoteError(null);
    }
    return;
  }
  if (!failedWrite || write.rev >= failedWrite.rev) {
    failedWrite = write;
  }
  notifyNoteError(outcome.error);
}

async function drainNotesQueue(): Promise<void> {
  const myEpoch = notesEpoch;
  while (queuedWrite !== null && myEpoch === notesEpoch) {
    const next = queuedWrite;
    queuedWrite = null;
    await sendNoteWrite(next, myEpoch);
  }
  if (myEpoch === notesEpoch) {
    inFlightFlush = null;
  }
}

function scheduleQueuedNoteFlush(retryFailed: boolean, targetSession: string | null): boolean {
  archiveMismatchedPendingWork(targetSession);
  enqueuePendingNoteWrite();
  if (
    retryFailed
    && queuedWrite === null
    && inFlightFlush === null
    && failedWrite !== null
    && !sessionsDiffer(failedWrite.session, targetSession)
  ) {
    queuedWrite = failedWrite;
  }
  if (queuedWrite !== null && inFlightFlush === null) {
    inFlightFlush = drainNotesQueue();
  }
  return inFlightFlush !== null || pendingNotes !== null || queuedWrite !== null;
}

function getCurrentFailedFlushResult(targetSession: string | null): NotesFlushResult {
  if (
    failedWrite
    && !sessionsDiffer(failedWrite.session, targetSession)
    && (!lastKnownNotes || sessionsDiffer(lastKnownNotes.session, failedWrite.session) || failedWrite.rev >= lastKnownNotes.rev)
  ) {
    return {
      ok: false,
      error: lastNoteError ?? "Couldn't save your live notes. Try again before stopping.",
    };
  }
  return { ok: true, error: null };
}

async function flushNotesDraft(retryFailed: boolean, targetSession: string | null): Promise<NotesFlushResult> {
  const startEpoch = notesEpoch;
  let allowRetryFailed = retryFailed;
  while (startEpoch === notesEpoch) {
    const hasWork = scheduleQueuedNoteFlush(allowRetryFailed, targetSession);
    allowRetryFailed = false;
    const active = inFlightFlush;
    if (active) {
      await active;
      continue;
    }
    if (!hasWork) break;
  }
  if (startEpoch !== notesEpoch) {
    return { ok: true, error: null };
  }
  return getCurrentFailedFlushResult(targetSession);
}

export const notesDraft = {
  /** True while an edit typed or blurred here has not finished saving. */
  get pending(): boolean { return isNotesWritePending(); },
  latestForSession(session: string | null): string | null {
    if (!lastKnownNotes) return null;
    if (lastKnownNotes.session === null || session === null || lastKnownNotes.session === session) {
      return lastKnownNotes.text;
    }
    return null;
  },
  orphanedDrafts(): readonly NoteSnapshot[] {
    return orphanedFailedDrafts;
  },
  reset() {
    if (pendingNotes) {
      clearTimeout(pendingNotes.timer);
      pendingNotes = null;
    }
    notesEpoch += 1;
    queuedWrite = null;
    failedWrite = null;
    orphanedFailedDrafts = [];
    inFlightFlush = null;
    lastKnownNotes = null;
    notesRev += 1;
    ackedNotesRev = notesRev;
    notifyNoteError(null);
  },
  set(text: string, session: string | null) {
    archiveMismatchedFailedWrite(session);
    if (pendingNotes) clearTimeout(pendingNotes.timer);
    pendingNotes = {
      text,
      session,
      timer: setTimeout(() => { void notesDraft.flush({ retryFailed: false, session }); }, 400),
    };
    notifyNotesChanged(text, session);
  },
  flush(opts?: { retryFailed?: boolean; session?: string | null }): Promise<NotesFlushResult> {
    const retryFailed = opts?.retryFailed ?? true;
    const session = opts?.session ?? null;
    return flushNotesDraft(retryFailed, session);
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

export function useMeetingsNow(): number {
  return useContext(NowCtx);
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
