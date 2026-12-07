import { useCallback, useEffect, useRef, useState } from "react";
import { call, isNative, onPush } from "../bridge";
import { MicPicker } from "../components/MeetingPanel";
import { BrandMark } from "../components/AppLogo";
import { Icons } from "../components/Icons";
import { autoStopHeadline, autoStopLeft, liveElapsed, notesDraft, useMeetings } from "../meetings";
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

function MeterBars({ level, paused }: { level: number; paused: boolean }) {
  const clamped = paused ? 0 : Math.max(0, Math.min(1, level));
  const bars = [
    Math.round(28 + clamped * 52),
    Math.round(36 + clamped * 64),
    Math.round(24 + clamped * 46),
  ];
  return (
    <span className={"comp-bars" + (paused ? " paused" : "")} aria-hidden="true">
      {bars.map((pct, idx) => (
        <i key={idx} style={{ transform: `scaleY(${(pct / 100).toFixed(2)})` }} />
      ))}
    </span>
  );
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
  const continuingId = !isWindowsPlatform()
    ? (isDetecting ? (live?.continuingMeetingId ?? null) : (matchingFocus?.recordedMeetingId ?? null))
    : null;
  const continuingTitle = isDetecting
    ? (live?.continuingMeetingTitle ?? title)
    : (matchingFocus?.title ?? title);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => { if (e.key === "Escape") onDismiss(); };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  }, [onDismiss]);

  if (isError && live) {
    return (
      <div className="comp-detect is-err" role="alertdialog" aria-labelledby="detect-question">
        <div className="comp-detect-w">
          <span className="comp-detect-q" id="detect-question">{title}</span>
          <span className="comp-detect-sub" title={live.error ?? "Recording failed"}>
            <span className="ttl">{live.error ?? "Recording failed"}</span>
          </span>
        </div>
        <div className="comp-detect-a">
          <button type="button" className="btn p sm" onClick={() => void keepRecording()} disabled={busy}>
            Retry
          </button>
          <button
            type="button"
            className="comp-x"
            onClick={onDismiss}
            disabled={busy}
            aria-label="Dismiss"
            title="Dismiss (Esc)"
          >
            <Icons.x />
          </button>
        </div>
      </div>
    );
  }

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
      className="comp-detect"
      role="alertdialog"
      aria-labelledby="detect-question"
      aria-describedby="detect-title"
    >
      <div className="comp-detect-w">
        <span className="comp-detect-q" id="detect-question">
          {continuingId ? "Rejoined meeting — continue recording?" : "Meeting available — record it?"}
        </span>
        <span className="comp-detect-sub" id="detect-title" title={continuingId ? continuingTitle : title}>
          <BrandMark source={joinUrl ? { url: joinUrl } : { appName }} size={13} fallback={<Icons.meeting />} />
          <span className="ttl">{continuingId ? continuingTitle : title}</span>
          {appName && <span className="app">· {appName}</span>}
        </span>
      </div>
      <div className="comp-detect-a">
        <button type="button" className="btn p sm" onClick={handleAction} disabled={busy}>
          <span className="mp-dot" />
          {continuingId ? (joinUrl ? "Join + Continue" : "Continue") : (joinUrl ? "Join + Record" : "Record")}
        </button>
        {continuingId && (
          <button
            type="button"
            className="btn s sm"
            onClick={() => void record(targetEventId, { forceNew: true })}
            disabled={busy}
          >
            Start new
          </button>
        )}
        <button
          type="button"
          className="comp-x"
          onClick={onDismiss}
          disabled={busy}
          aria-label="Not now"
          aria-keyshortcuts="Escape"
          title="Not now (Esc)"
        >
          <Icons.x />
        </button>
      </div>
      {actionError && <p className="mp-alert" role="alert">{actionError}</p>}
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
function GlassBars({ me, them, paused }: { me: number; them: number; paused: boolean }) {
  const level = paused ? 0 : Math.max(0, Math.min(1, Math.max(me, them)));
  return (
    <span
      className={"comp-g-bars" + (paused ? " paused" : "")}
      data-voice={level < 0.06 ? undefined : me >= them ? "me" : "them"}
      style={{ "--lvl": level.toFixed(3) } as React.CSSProperties}
      aria-hidden="true"
    >
      {GLASS_BAR_REACH.map((k, i) => <i key={i} style={{ "--k": k } as React.CSSProperties} />)}
    </span>
  );
}

/** Which tab the dock shows: the glass tab on the Mac, where it is the one
 *  meeting indicator; the classic pill elsewhere. */
function DockPill(props: { setMode: (m: ActiveCompanionMode | "open-main") => void }) {
  return isWindowsPlatform() ? <ClassicDockPill {...props} /> : <GlassDockPill {...props} />;
}

/** The meeting tab on the same principles as the dictation Glass pill:
 *  34 high, 21 discs, 8 gaps, 6.5 inset. Left, what is happening (recording);
 *  middle, the live sound; right, the one thing you can always do (stop).
 *  Pause and the notes panel come out on hover or keyboard focus. */
function GlassDockPill({ setMode }: { setMode: (m: ActiveCompanionMode | "open-main") => void }) {
  const { data, busy, now, recording, stop, togglePause, keepRecording } = useMeetings();
  const live = data?.live;
  const paused = Boolean(live?.paused);
  const stopIn = recording ? autoStopLeft(live, now) : null;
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
      className={"comp-pill comp-glass" + (recording ? " is-rec" : "") + (paused ? " is-paused" : "")}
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
          <GlassBars me={level.me} them={level.them} paused={paused} />
          <span className="comp-g-time">{live ? liveElapsed(live, now) : "0:00"}</span>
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

function ClassicDockPill({ setMode }: { setMode: (m: ActiveCompanionMode | "open-main") => void }) {
  const { data, busy, now, recording, stop, togglePause, keepRecording } = useMeetings();
  const live = data?.live;
  const paused = Boolean(live?.paused);
  const stopIn = recording ? autoStopLeft(live, now) : null;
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
    if (d && !d.dragging && !(e.target as HTMLElement).closest("button")) {
      setMode("panel");
    }
  };
  const onPointerCancel = () => { down.current = null; };

  const title = live?.title ?? "Meeting";

  return (
    <div
      className={"comp-pill" + (recording ? " is-rec" : "") + (paused ? " is-paused" : "")}
      onPointerDown={onPointerDown}
      onPointerMove={onPointerMove}
      onPointerUp={onPointerUp}
      onPointerCancel={onPointerCancel}
      aria-label={`Recording ${title}`}
    >
      {stopIn != null ? (
        <>
          <span className="comp-countdown" role="timer" aria-live="off">Stops in {stopIn}s</span>
          <span className="comp-pill-sp" />
          <button
            type="button"
            className="comp-pill-keep"
            onClick={() => void keepRecording()}
            disabled={busy}
            title="The call ended. Keep recording anyway."
          >
            Keep
          </button>
          <button
            type="button"
            className="comp-pill-stop"
            onClick={() => void stop()}
            disabled={busy}
            aria-label="Stop recording"
            title="Stop recording"
          >
            <span className="sq" aria-hidden="true" />
          </button>
        </>
      ) : (
        <>
          <span className={"mc-rec" + (paused ? " paused" : "")} aria-hidden="true" />
          <span className="comp-time">{live ? liveElapsed(live, now) : "0:00"}</span>
          <MeterBars level={Math.max(level.me, level.them)} paused={paused} />
          <span className="comp-pill-sp" />
          <button
            type="button"
            className="comp-ico"
            onClick={() => void togglePause()}
            disabled={busy}
            aria-label={paused ? "Resume recording" : "Pause recording"}
            title={paused ? "Resume recording" : "Pause recording"}
          >
            {paused ? <Icons.play /> : <Icons.pause />}
          </button>
          <button
            type="button"
            className="comp-pill-stop"
            onClick={() => void stop()}
            disabled={busy}
            aria-label="Stop recording"
            title="Stop recording"
          >
            <span className="sq" aria-hidden="true" />
          </button>
          <button
            type="button"
            className="comp-ico"
            onClick={() => setMode("panel")}
            aria-label="Meeting controls"
            title="Meeting controls"
          >
            <Icons.chevDown />
          </button>
        </>
      )}
    </div>
  );
}

function ControlPopover({ setMode }: { setMode: (m: ActiveCompanionMode | "open-main") => void }) {
  const { data, busy, now, recording, stop, togglePause, bookmark, keepRecording } = useMeetings();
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
  const pageOpenedDetect = useRef(false);
  const { data, recording, focus, focusStatus, dismiss } = useMeetings();
  const live = data?.live;
  const processing = live?.phase === "processing" || live?.phase === "saved";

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
    ? `detect:${live.eventId ?? live.title ?? live.appName ?? ""}`
    : `event:${focus?.id ?? ""}`;
  const shouldShowDetect = meetingAvailable && !dismissedKeys.has(promptKey);

  useEffect(() => {
    const unsubscribe = onPush((e) => {
      if (e.name === "companion.mode") {
        const nextRaw = (e.payload as { mode: string }).mode;
        if (nextRaw === "closed" || nextRaw === "close") return;
        const next = normalizeMode(nextRaw);
        if (next !== "detect") pageOpenedDetect.current = false;
        setModeState(next);
      }
    });
    if (isNativeRuntime()) void call("app.ready").catch(() => undefined);
    return unsubscribe;
  }, []);

  const setMode = useCallback(async (m: ActiveCompanionMode | "close" | "open-main") => {
    if (m !== "detect") pageOpenedDetect.current = false;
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
    if (mode === "dock" && shouldShowDetect && !recording) {
      pageOpenedDetect.current = true;
      void setMode("detect");
    } else if (
      mode === "detect" &&
      pageOpenedDetect.current &&
      data &&
      !recording &&
      !processing &&
      live?.phase !== "detecting" &&
      live?.phase !== "error" &&
      !meetingAvailable
    ) {
      pageOpenedDetect.current = false;
      void setMode("close");
    }
  }, [isPreview, mode, shouldShowDetect, data, recording, processing, live?.phase, meetingAvailable, setMode]);

  const handleDismissPrompt = useCallback(async () => {
    pageOpenedDetect.current = false;
    setDismissedKeys((prev) => {
      if (prev.has(promptKey)) return prev;
      const next = new Set(prev);
      next.add(promptKey);
      return next;
    });
    if (live?.phase === "detecting" || live?.phase === "error") {
      await dismiss();
    }
    await setMode("close");
  }, [promptKey, live?.phase, dismiss, setMode]);

  // Never linger on processing or saved phases; those happen in the main app.
  if (!isPreview && (!data || !live || processing) && !(mode === "detect" && calendarNowAvailable)) {
    return null;
  }

  return (
    <div className={"companion-root mode-" + mode}>
      {mode === "panel"
        ? <ControlPopover setMode={setMode} />
        : mode === "detect"
          ? <DetectCard onDismiss={handleDismissPrompt} />
          : <DockPill setMode={setMode} />}
    </div>
  );
}
