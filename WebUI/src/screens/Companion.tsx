import { useCallback, useEffect, useRef, useState } from "react";
import { call, isNative, onPush, type LiveMeeting, type MeetingsToday } from "../bridge";
import { MicPicker } from "../components/MeetingPanel";
import { Icons } from "../components/Icons";
import { autoStopHeadline, autoStopLeft, liveElapsed, notesDraft, useMeetings, useMeetingsNow } from "../meetings";
import { isWindowsPlatform } from "../platform";

// Compact floating meeting companion:
// - detect: non-focus-stealing prompt card when a call starts
// - dock:   the glass tab (● waveform 12:34 ■; pause and ▾ on hover). Windows keeps the classic pill.
// - panel:  compact controls popover (Pause, Bookmark, Stop, Mic, Open in Resonant)
// Closes immediately when recording stops — post-processing happens in the main app.

type ActiveCompanionMode = "dock" | "detect" | "panel";

const isNativeRuntime = () => isNative || Boolean(window.webkit?.messageHandlers?.resonant);

function normalizeMode(raw: string | null | undefined): ActiveCompanionMode {
  if (raw === "detect") return "detect";
  if (raw === "panel") return "panel";
  return "dock";
}

const isActiveOrErrorPhase = (phase: string | undefined) =>
  phase === "recording" || phase === "starting" || phase === "processing" || phase === "error";

const detectPromptKey = (live: Pick<LiveMeeting, "eventId" | "title" | "appName">) =>
  `detect:${live.eventId ?? live.title ?? live.appName ?? ""}`;

function isSameOrIdlePrompt(
  updatedLive: LiveMeeting | null | undefined,
  targetKey: string,
): boolean {
  if (isActiveOrErrorPhase(updatedLive?.phase)) return false;
  if (updatedLive?.phase !== "detecting") return true;
  return detectPromptKey(updatedLive) === targetKey;
}

function canCloseAfterDismiss(
  updatedLive: LiveMeeting | null | undefined,
  targetKey: string,
  latest: { promptKey: string; live: LiveMeeting | null | undefined; recording: boolean; processing: boolean },
): boolean {
  if (!isSameOrIdlePrompt(updatedLive, targetKey)) return false;
  if (latest.recording || latest.processing) return false;
  return isSameOrIdlePrompt(latest.live, targetKey) && !(latest.live?.phase === "detecting" && latest.promptKey !== targetKey);
}

function performPromptDismiss(
  phase: LiveMeeting["phase"] | undefined,
  eventId: string | undefined,
  dismiss: () => Promise<MeetingsToday | undefined>,
  dismissEvent: (eventId: string) => Promise<MeetingsToday | undefined>,
): Promise<MeetingsToday | undefined> {
  if (phase === "detecting" || phase === "error") return dismiss();
  if (eventId) return dismissEvent(eventId);
  return Promise.resolve(undefined);
}

function useMeetingLevel(active: boolean): { me: number; them: number } {
  const [lv, setLv] = useState({ me: 0, them: 0 });
  useEffect(() => {
    if (!active) { setLv({ me: 0, them: 0 }); return; }
    if (isNativeRuntime()) return onPush((e) => { if (e.name === "meeting.level") setLv(e.payload); });
    let t = 0; // dev server and canvas preview
    const id = setInterval(() => {
      t += 0.16;
      const turn = Math.sin(t * 0.35) > 0;
      const v = (base: number) => Math.max(0, Math.min(1, base + Math.sin(t * 3.3) * 0.2 + Math.sin(t * 1.7) * 0.15));
      setLv({ me: turn ? v(0.55) : v(0.05), them: turn ? v(0.05) : v(0.5) });
    }, 70);
    return () => clearInterval(id);
  }, [active]);
  return lv;
}

function DetectCard({ onDismiss }: { onDismiss: () => void }) {
  const { data, busy, actionError, focus, focusStatus, record, join, joinAndRecord, continueMeeting, keepRecording } = useMeetings();
  const live = data?.live;
  const isError = live?.phase === "error";
  const isDetecting = live?.phase === "detecting";
  const matchingFocus = !isDetecting && focusStatus === "now" ? focus : undefined;
  const title = live?.title ?? matchingFocus?.title ?? "Meeting";
  const appName = live?.appName ?? null;
  const joinUrl = isDetecting ? (live?.detectUrl ?? null) : (matchingFocus?.url ?? null);
  const targetEventId = isDetecting ? (live?.eventId ?? undefined) : matchingFocus?.id;
  const continuingId = isDetecting
    ? (live?.continuingMeetingId ?? null)
    : (matchingFocus?.recordedMeetingId ?? null);
  const continuingTitle = isDetecting
    ? (live?.continuingMeetingTitle ?? title)
    : (matchingFocus?.title ?? title);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => { if (e.key === "Escape") onDismiss(); };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  }, [onDismiss]);

  const isErr = Boolean(isError && live);
  const displayTitle = continuingId ? continuingTitle : title;
  const primaryLabel = continuingId ? (joinUrl ? "Join + Continue" : "Continue") : (joinUrl ? "Join + Record" : "Record");
  const cardTitle = isErr ? title : !continuingId && title === "Meeting" && appName ? `${appName} meeting` : displayTitle;
  const statusKind = continuingId ? "Rejoined" : isDetecting ? "Detected" : "Starting now";
  const cardSub = isErr ? (live?.error ?? "Recording failed") : appName && appName !== cardTitle && cardTitle !== `${appName} meeting` ? appName : null;

  const handleAction = () => {
    if (continuingId) {
      if (joinUrl && !isDetecting && targetEventId) {
        join(targetEventId);
        void continueMeeting(continuingId);
      } else if (joinUrl && isDetecting) {
        void joinAndRecord(targetEventId);
      } else {
        void continueMeeting(continuingId);
      }
      return;
    }
    if (joinUrl) void joinAndRecord(targetEventId);
    else void record(targetEventId);
  };

  return (
    <div
      className={"comp-detect" + (isErr ? " is-err" : "") + (!isErr && actionError ? " has-err" : "")}
      role="alertdialog"
      aria-labelledby="detect-question"
      aria-describedby={cardSub ? "detect-sub" : "detect-eyebrow"}
    >
      <div className="comp-detect-head comp-cap">
        <span className="comp-detect-disc" aria-hidden="true">
          {isErr ? (
            <svg viewBox="0 0 16 16" width={12} height={12} fill="currentColor">
              <path d="M7.13 2.5a1 1 0 0 1 1.74 0l5.2 9.1A1 1 0 0 1 13.2 13.1H2.8a1 1 0 0 1-.87-1.5l5.2-9.1ZM8 5.6a.75.75 0 0 0-.75.75v2.6a.75.75 0 0 0 1.5 0v-2.6A.75.75 0 0 0 8 5.6Zm0 5.9a.85.85 0 1 0 0-1.7.85.85 0 0 0 0 1.7Z" />
            </svg>
          ) : (
            <span className="comp-d-dot" />
          )}
        </span>
        <span className="comp-detect-eyebrow" id="detect-eyebrow">{isErr ? "Recording failed" : statusKind}</span>
        <button type="button" className="comp-x" onClick={onDismiss} disabled={busy} aria-label={isErr ? "Dismiss" : "Not now"} aria-keyshortcuts="Escape">
          <Icons.x />
        </button>
      </div>
      <div className="comp-detect-w comp-cap">
        <span className="comp-detect-q" id="detect-question">{cardTitle}</span>
        {cardSub && <span className="comp-detect-sub" id="detect-sub">{cardSub}</span>}
      </div>
      <div className="comp-detect-a">
        <button type="button" className="comp-d-btn pri comp-cap" onClick={isErr ? () => void keepRecording() : handleAction} disabled={busy}>
          <span className="comp-d-ico" aria-hidden="true">
            <svg viewBox="0 0 16 16" width={12} height={12} fill={isErr || joinUrl ? "none" : "currentColor"} stroke={isErr || joinUrl ? "currentColor" : "none"} strokeWidth={1.6} strokeLinecap="round" strokeLinejoin="round">
              <path d={isErr ? "M12.6 8.2A4.6 4.6 0 1 1 11 4.6M11.6 2.4v2.8H8.8" : joinUrl ? "M5 11l6-6M6.5 5H11v4.5" : "M5.5 3.8l6.8 4.2-6.8 4.2V3.8z"} />
            </svg>
          </span>
          {isErr ? "Retry" : primaryLabel}
        </button>
        {!isErr && continuingId && (
          <button type="button" className="comp-d-btn sec comp-cap" onClick={() => void record(targetEventId, { forceNew: true })} disabled={busy}>
            Start new
          </button>
        )}
      </div>
      {!isErr && actionError && <p className="comp-detect-err comp-cap" role="alert">{actionError}</p>}
    </div>
  );
}

/** Bar `i` of 15: the middle reaches highest, with a little unevenness so it
 *  reads as a voice. The same shape as the dictation Glass pill's waveform. */
const glassBarReach = (i: number) =>
  (0.25 + 0.75 * Math.exp(-(((i - 7) / 4.4) ** 2))) * (0.62 + 0.38 * Math.abs(Math.sin(i * 2.1)));
const GLASS_BAR_REACH = Array.from({ length: 15 }, (_, i) => glassBarReach(i).toFixed(3));

/** The glass tab's waveform. The tips pick up who is talking: orange for
 *  you, lilac for the other side of the call. */
function GlassBars({
  me,
  them,
  paused,
  hasWarning = false,
}: {
  me: number;
  them: number;
  paused: boolean;
  hasWarning?: boolean;
}) {
  const level = paused ? 0 : Math.max(0, Math.min(1, Math.max(me, them)));
  return (
    <span
      className={"comp-g-bars" + (paused ? " paused" : "") + (hasWarning ? " has-warning" : "")}
      data-voice={level < 0.06 ? undefined : me >= them ? "me" : "them"}
      data-warning={hasWarning ? "true" : undefined}
      style={{ "--lvl": level.toFixed(3) } as React.CSSProperties}
      aria-hidden="true"
    >
      {GLASS_BAR_REACH.map((k, i) => <i key={i} style={{ "--k": k } as React.CSSProperties} />)}
    </span>
  );
}

/** The meeting tab on the same principles as the dictation Glass pill:
 *  34 high, 21 discs, 8 gaps, 6.5 inset. Left, what is happening (recording);
 *  middle, the live sound; right, the one thing you can always do (stop).
 *  Pause and the notes panel come out on hover or keyboard focus. */
function GlassDockPill({ setMode }: { setMode: (m: ActiveCompanionMode | "open-main") => void }) {
  const { data, busy, recording, stop, togglePause, keepRecording } = useMeetings();
  const now = useMeetingsNow();
  const live = data?.live;
  const paused = Boolean(live?.paused);
  const stopIn = recording ? autoStopLeft(live, now) : null;
  const healthWarning = isWindowsPlatform() && recording && !paused ? (live?.audioHealth?.trim() || null) : null;
  const level = useMeetingLevel(recording && !paused);
  const down = useRef<{ x: number; y: number; dragging: boolean } | null>(null);

  const onPointerDown = (e: React.PointerEvent) => {
    if (e.button !== 0 || (e.target as HTMLElement).closest("button")) return;
    down.current = { x: e.screenX, y: e.screenY, dragging: false };
  };
  const onPointerMove = (e: React.PointerEvent) => {
    const d = down.current;
    if (!d || d.dragging) return;
    if (Math.abs(e.screenX - d.x) + Math.abs(e.screenY - d.y) > 4) {
      d.dragging = true;
      if (isNativeRuntime()) void call("window.drag");
    }
  };
  const onPointerUp = (e: React.PointerEvent) => {
    const d = down.current;
    down.current = null;
    if (d && !d.dragging && !(e.target as HTMLElement).closest("button")) setMode("panel");
  };
  const onPointerCancel = () => { down.current = null; };

  // No tooltips here: the window is 44 pt tall, so a tip would cover the pill it describes.
  const title = live?.title ?? "Meeting";
  const warningButton = healthWarning ? (
    <button
      type="button"
      className="comp-g-btn comp-g-warn"
      onClick={() => setMode("panel")}
      aria-label={healthWarning}
    >
      <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
        <path d="M8 2.4 14 13.2H2L8 2.4Z" />
        <path d="M8 6.4v3" />
        <circle cx="8" cy="11.3" r=".6" fill="currentColor" stroke="none" />
      </svg>
    </button>
  ) : null;
  const stopButton = (
    <button
      type="button"
      className="comp-g-btn comp-g-stop"
      onClick={() => void stop()}
      disabled={busy}
      aria-label="Stop recording"
    >
      <span className="sq" aria-hidden="true" />
    </button>
  );

  return (
    <div
      className={"comp-pill comp-glass" + (recording ? " is-rec" : "") + (paused ? " is-paused" : "") + (healthWarning ? " has-warning" : "")}
      onPointerDown={onPointerDown}
      onPointerMove={onPointerMove}
      onPointerUp={onPointerUp}
      onPointerCancel={onPointerCancel}
      aria-label={`Recording ${title}`}
    >
      <span className="comp-g-disc"><span className={"mc-rec" + (paused ? " paused" : "")} aria-hidden="true" /></span>
      {stopIn != null ? (
        <>
          <span className="comp-g-time comp-countdown" role="timer" aria-live="off">Stops in {stopIn}s</span>
          {warningButton}
          <button
            type="button"
            className="comp-g-keep"
            onClick={() => void keepRecording()}
            disabled={busy}
            aria-label="Keep recording"
          >
            Keep
          </button>
          {stopButton}
        </>
      ) : (
        <>
          <GlassBars me={level.me} them={level.them} paused={paused} hasWarning={Boolean(healthWarning)} />
          <span className="comp-g-time">{live ? liveElapsed(live, now) : "0:00"}</span>
          {warningButton}
          <span className="comp-g-more">
            <button
              type="button"
              className="comp-g-btn"
              onClick={() => void togglePause()}
              disabled={busy}
              aria-label={paused ? "Resume recording" : "Pause recording"}
            >
              {paused ? <Icons.play /> : <Icons.pause />}
            </button>
            <button
              type="button"
              className="comp-g-btn"
              onClick={() => setMode("panel")}
              aria-label="Meeting controls"
            >
              <Icons.chevDown />
            </button>
          </span>
          {stopButton}
        </>
      )}
    </div>
  );
}

function ControlPopover({ setMode }: { setMode: (m: ActiveCompanionMode | "open-main") => void }) {
  const { data, busy, recording, stop, togglePause, bookmark, keepRecording } = useMeetings();
  const now = useMeetingsNow();
  const [marked, setMarked] = useState(false);
  useEffect(() => {
    if (!marked) return;
    const id = setTimeout(() => setMarked(false), 1600);
    return () => clearTimeout(id);
  }, [marked]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape" && !e.defaultPrevented) {
        setMode("dock");
      }
    };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  }, [setMode]);

  const live = data?.live;
  const paused = Boolean(live?.paused);
  const stopIn = recording ? autoStopLeft(live, now) : null;
  const title = live?.title ?? "Meeting";

  return (
    <aside className="comp-pop" aria-label="Meeting controls">
      <header className="comp-pop-h">
        <span className={"mc-rec" + (paused ? " paused" : "")} aria-hidden="true" />
        <span className="comp-pop-t" title={title}>{title}</span>
        <span className="comp-pop-time">{live ? liveElapsed(live, now) : "0:00"}</span>
        <button
          type="button"
          className="comp-ico"
          onClick={() => setMode("dock")}
          aria-label="Collapse controls"
          title="Collapse controls (Esc)"
        >
          <Icons.x />
        </button>
      </header>

      <div className="comp-pop-actions">
        <button
          type="button"
          className="btn s sm"
          onClick={() => void togglePause()}
          disabled={busy}
        >
          {paused ? <><Icons.play />Resume</> : <><Icons.pause />Pause</>}
        </button>
        <button
          type="button"
          className="btn s sm"
          onClick={async () => setMarked(await bookmark())}
          disabled={paused}
          aria-label="Bookmark this moment"
          title="Bookmark this moment"
        >
          {marked ? <><Icons.check />Marked</> : <><Icons.bookmark />Bookmark</>}
        </button>
        <button
          type="button"
          className="btn p sm"
          onClick={() => void stop()}
          disabled={busy}
        >
          <span className="mp-sq" aria-hidden="true" />Stop
        </button>
      </div>
      <span className="sr-only" role="status">{marked ? "Bookmarked" : ""}</span>

      {stopIn != null && (
        <div className="comp-pop-alert" role="status">
          <span>{autoStopHeadline(live)} · Stops in <b>{stopIn}s</b></span>
          <button type="button" className="btn s sm" onClick={() => void keepRecording()} disabled={busy}>
            Keep
          </button>
        </div>
      )}

      {(live?.error || live?.audioHealth) && (
        <p className="comp-pop-warn">{live.error ?? live.audioHealth}</p>
      )}

      <div className="comp-pop-mic">
        <MicPicker side="top" />
      </div>

      <footer className="comp-pop-f">
        <button
          type="button"
          className="comp-open-main"
          onClick={() => setMode("open-main")}
        >
          <Icons.external />
          <span>Open in Resonant</span>
        </button>
      </footer>
    </aside>
  );
}

/** Minimal floating meeting companion (detect card, fixed floating pill, or compact control popover). */
export function Companion() {
  const initialParam = new URLSearchParams(location.search).get("mode");
  const isPreview = !isNativeRuntime() && Boolean(initialParam);
  const [mode, setModeState] = useState<ActiveCompanionMode>(() => normalizeMode(initialParam));
  const [dismissedKeys, setDismissedKeys] = useState<Set<string>>(() => new Set());
  const [recordedEventIds, setRecordedEventIds] = useState<Set<string>>(() => new Set());
  const autoClosedIdleRef = useRef(false);
  const { data, snapshotSeq, requestRefresh, recording, focus, focusStatus, dismiss, dismissEvent } = useMeetings();
  const [minSeqForAutoClose, setMinSeqForAutoClose] = useState(0);
  const requestRefreshRef = useRef(requestRefresh);
  const live = data?.live;
  const processing = live?.phase === "processing" || live?.phase === "saved";

  useEffect(() => {
    requestRefreshRef.current = requestRefresh;
  }, [requestRefresh]);

  useEffect(() => {
    if (!recording) return;
    const ids: string[] = [];
    if (live?.eventId) ids.push(live.eventId);
    if (focusStatus === "now" && focus?.id) ids.push(focus.id);
    if (!ids.length) return;
    setRecordedEventIds((prev) => {
      if (ids.every((id) => prev.has(id))) return prev;
      const next = new Set(prev);
      ids.forEach((id) => next.add(id));
      return next;
    });
  }, [recording, live?.eventId, focusStatus, focus?.id]);

  const calendarNowAvailable = focusStatus === "now" && Boolean(focus?.id) && !recordedEventIds.has(focus!.id);
  const meetingAvailable = !recording && !processing && (live?.phase === "detecting" || live?.phase === "error" || calendarNowAvailable);
  const promptKey = live?.phase === "detecting" || live?.phase === "error"
    ? detectPromptKey(live)
    : `event:${focus?.id ?? ""}`;
  const shouldShowDetect = meetingAvailable && !dismissedKeys.has(promptKey);
  const hostModeSeqRef = useRef(0);
  const latestPromptRef = useRef({ promptKey, live, recording, processing });

  useEffect(() => {
    latestPromptRef.current = { promptKey, live, recording, processing };
  }, [promptKey, live, recording, processing]);

  useEffect(() => {
    const unsubscribe = onPush((e) => {
      if (e.name === "companion.mode") {
        const nextRaw = (e.payload as { mode: string }).mode;
        if (nextRaw === "closed" || nextRaw === "close") return;
        hostModeSeqRef.current += 1;
        autoClosedIdleRef.current = false;
        setMinSeqForAutoClose(requestRefreshRef.current());
        setModeState(normalizeMode(nextRaw));
      }
    });
    if (isNativeRuntime()) void call("app.ready").catch(() => undefined);
    return unsubscribe;
  }, []);

  const setMode = useCallback(async (m: ActiveCompanionMode | "close" | "open-main") => {
    await notesDraft.flush();
    if (m === "open-main") {
      setModeState("dock");
      if (isNativeRuntime()) void call("companion.mode", { mode: "open-main" });
      return;
    }
    if (m !== "close") setModeState(m);
    if (isNativeRuntime()) void call("companion.mode", { mode: m });
  }, []);

  useEffect(() => {
    if (isPreview) return;
    if (recording || processing || shouldShowDetect) {
      autoClosedIdleRef.current = false;
    }
    const awaitingHostRefresh = snapshotSeq < minSeqForAutoClose;
    if (!awaitingHostRefresh && mode === "dock" && shouldShowDetect && !recording) {
      autoClosedIdleRef.current = false;
      void setMode("detect");
    } else if (
      data && !awaitingHostRefresh && !recording && !processing && !shouldShowDetect &&
      live?.phase !== "detecting" && live?.phase !== "error" &&
      (mode === "detect" || (!live && mode === "dock")) && !autoClosedIdleRef.current
    ) {
      autoClosedIdleRef.current = true;
      void setMode("close");
    }
  }, [isPreview, mode, shouldShowDetect, data, snapshotSeq, minSeqForAutoClose, recording, processing, live, setMode]);

  const handleDismissPrompt = useCallback(async () => {
    const targetKey = promptKey;
    const startModeSeq = hostModeSeqRef.current;
    const eventId = calendarNowAvailable ? focus?.id : undefined;
    const updated = await performPromptDismiss(live?.phase, eventId, dismiss, dismissEvent);
    setDismissedKeys((prev) => (prev.has(targetKey) ? prev : new Set(prev).add(targetKey)));
    if (hostModeSeqRef.current !== startModeSeq || !updated) return;
    if (!canCloseAfterDismiss(updated.live, targetKey, latestPromptRef.current)) return;
    autoClosedIdleRef.current = true;
    await setMode("close");
  }, [promptKey, live?.phase, calendarNowAvailable, focus, dismiss, dismissEvent, setMode]);

  // Never linger on processing/saved phases or show a detect prompt during active capture.
  if (
    !isPreview &&
    (
      (mode === "detect" && recording) ||
      ((!data || !live || processing) && !(mode === "detect" && calendarNowAvailable))
    )
  ) {
    return null;
  }

  return (
    <div className={"companion-root mode-" + mode}>
      {mode === "panel"
        ? <ControlPopover setMode={setMode} />
        : mode === "detect"
          ? <DetectCard onDismiss={handleDismissPrompt} />
          : <GlassDockPill setMode={setMode} />}
    </div>
  );
}
