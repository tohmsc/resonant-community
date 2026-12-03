import { useCallback, useEffect, useRef, useState } from "react";
import { call, isNative, onPush, type CompanionMode } from "../bridge";
import { MeetingPanel } from "../components/MeetingPanel";
import { BrandMark } from "../components/AppLogo";
import { Hole } from "../components/Mark";
import { Icons } from "../components/Icons";
import { autoStopLeft, liveElapsed, notesDraft, useMeetings } from "../meetings";
import { micDescription, shortMicName } from "../micLabel";

// The floating meeting companion, laid out like Granola's meeting widget:
// a tab on the right edge of the screen that shows the call's audio, widens
// on hover and opens your notes on click; a card at the top right when a
// meeting is detected. Drawn in Resonant's look: the hole is the tab.

function useMeetingLevel(active: boolean): { me: number; them: number } {
  const [lv, setLv] = useState({ me: 0, them: 0 });
  useEffect(() => {
    if (!active) { setLv({ me: 0, them: 0 }); return; }
    if (isNative) return onPush((e) => { if (e.name === "meeting.level") setLv(e.payload); });
    let t = 0; // dev server and canvas: a simulated conversation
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

function MeetingAvailableTooltip({
  onDismiss,
  autoFocus = false,
}: {
  onDismiss: () => void;
  autoFocus?: boolean;
}) {
  const { data, busy, focus, focusStatus, record, joinAndRecord } = useMeetings();
  const live = data?.live;
  const isDetecting = live?.phase === "detecting";
  const matchingFocus = !isDetecting && focusStatus === "now" ? focus : undefined;
  const title = live?.title ?? matchingFocus?.title ?? "Meeting";
  const appName = live?.appName ?? null;
  const joinUrl = isDetecting ? (live?.detectUrl ?? null) : (matchingFocus?.url ?? null);
  const targetEventId = isDetecting ? (live?.eventId ?? undefined) : matchingFocus?.id;
  const cardRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (autoFocus) cardRef.current?.focus({ preventScroll: true });
  }, [autoFocus]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => { if (e.key === "Escape") onDismiss(); };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  }, [onDismiss]);

  const handleAction = () => {
    if (joinUrl) joinAndRecord(targetEventId);
    else record(targetEventId);
  };

  return (
    <div
      className="dock-tip"
      ref={cardRef}
      tabIndex={-1}
      role="alertdialog"
      aria-labelledby="detect-question"
      aria-describedby="detect-title"
    >
      <div className="dock-tip-w">
        <span className="dock-tip-q" id="detect-question">Meeting available — record it?</span>
        <span className="dock-tip-sub" id="detect-title" title={title}>
          <BrandMark source={joinUrl ? { url: joinUrl } : { appName }} size={13} fallback={<Icons.meeting />} />
          <span className="ttl">{title}</span>
          {appName && <span className="app">· {appName}</span>}
        </span>
      </div>
      <div className="dock-tip-a">
        <button className="btn p sm" onClick={handleAction} disabled={busy}>
          <span className="mp-dot" />
          {joinUrl ? "Join + Record" : "Record"}
        </button>
        <button
          className="dock-tip-x"
          onClick={onDismiss}
          disabled={busy}
          aria-label="Not now"
          aria-keyshortcuts="Escape"
          title="Not now (Esc)"
        >
          <Icons.x />
        </button>
      </div>
    </div>
  );
}

function Dock({ open, setMode }: { open: boolean; setMode: (m: CompanionMode | "close") => void }) {
  const { data, busy, now, recording, focus, focusStatus, stop, record, join, joinAndRecord, keepRecording, applyToday } = useMeetings();
  const stopIn = recording ? autoStopLeft(data?.live, now) : null;
  const live = data?.live;
  const level = useMeetingLevel(recording);
  const timer = useRef<number | undefined>(undefined);
  const down = useRef<{ x: number; y: number; dragging: boolean } | null>(null);
  // "closing" plays the CSS collapse before the window narrows.
  const [closing, setClosing] = useState(false);
  // A pending hover open/close must not fire after the dock is gone (e.g. the
  // panel opened by keyboard mid-close would be forced back to the dock).
  useEffect(() => () => clearTimeout(timer.current), []);

  // Hover intent: open after 120ms so passing the edge doesn't flicker it;
  // close 300ms after leaving, collapse first, then narrow the window.
  const enter = () => {
    clearTimeout(timer.current);
    setClosing(false);
    if (!open) timer.current = window.setTimeout(() => setMode("dock-open"), 120);
  };
  const leave = () => {
    clearTimeout(timer.current);
    if (!open) return;
    timer.current = window.setTimeout(() => {
      setClosing(true);
      timer.current = window.setTimeout(() => { setClosing(false); setMode("dock"); }, 180);
    }, 300);
  };

  // The whole tab is one target, edge margin included, so a click anywhere on
  // it (or slammed against the screen edge) opens your notes; the buttons in
  // the widened tab keep their own clicks.
  // Press and move = drag the tab along the edge; press and release = open notes.
  const onButton = (e: React.PointerEvent) => !!(e.target as HTMLElement).closest("button:not(.dock-tab)");
  const onPointerDown = (e: React.PointerEvent) => {
    if (e.button !== 0 || onButton(e)) return;
    down.current = { x: e.screenX, y: e.screenY, dragging: false };
    // The window widens under the pointer while hovering; keep the release ours.
    (e.currentTarget as HTMLElement).setPointerCapture?.(e.pointerId);
  };
  const onPointerMove = (e: React.PointerEvent) => {
    const d = down.current;
    if (!d || d.dragging) return;
    if (Math.abs(e.screenX - d.x) + Math.abs(e.screenY - d.y) > 4) { d.dragging = true; if (isNative) call("window.drag"); }
  };
  const onPointerUp = () => {
    const d = down.current; down.current = null;
    if (d && !d.dragging) { clearTimeout(timer.current); setMode("panel"); }
  };
  const onPointerCancel = () => { down.current = null; };

  const title = live?.title ?? focus?.title ?? "Meeting";
  const processing = live?.phase === "processing";
  const expanded = open && !closing;
  // Which mic (and whether the call's audio) is being recorded, short enough
  // to sit beside the clock; the full name is in the button's label.
  const mic = recording ? shortMicName(live?.micName) : null;
  const micHeard = recording ? micDescription(live?.micName, live?.systemAudio) : null;
  const infoLabel = `Open notes for ${title}` + (micHeard ? `. Recording ${micHeard}` : "");
  // Join the call that's on now (or about to be). Not recording yet: joining
  // records it too, so the default is never "joined but forgot to record".
  const canJoin = !!focus?.url && (focusStatus === "now" || focusStatus === "soon") && !processing;
  const onJoin = () => {
    if (!focus) return;
    if (recording) join(focus.id);
    else void joinAndRecord(focus.id);
  };
  return (
    <div className="dock-wrap" onMouseEnter={enter} onMouseLeave={leave}
      onPointerDown={onPointerDown} onPointerMove={onPointerMove} onPointerUp={onPointerUp} onPointerCancel={onPointerCancel}>
      {/* One row on an 8px grid: every control is 32px tall with 8px clearance,
          so the info button's hover shape, Stop and the hole all share the
          tab's edges (24px end radius = 8px inset + 16px radius). */}
      <div className={"dock" + (expanded ? " open" : "") + (recording ? " is-rec" : "")}>
        {open && (
          <button className="dock-info" onClick={() => setMode("panel")} aria-label={infoLabel}>
            {recording
              ? <span className={"mc-rec" + (live?.paused ? " paused" : "")} aria-hidden="true" />
              : <BrandMark source={focus?.url ? { url: focus.url } : { appName: live?.appName ?? null }} size={14} fallback={<Icons.meeting />} />}
            {/* While the stop countdown runs it is the one thing to read: it takes the
                time and title's place, so Join, Keep and Stop still fit the 416px dock. */}
            {recording && live && stopIn == null && <span className="dock-time">{liveElapsed(live, now)}</span>}
            {(mic || live?.systemAudio) && stopIn == null && (
              <span className="dock-mic" aria-hidden="true">
                <Icons.mic />
                {mic && <span className="dock-mic-n">{mic}</span>}
                {live?.systemAudio && <Icons.speaker />}
              </span>
            )}
            {processing && <span className="dock-status">Writing up</span>}
            {stopIn != null
              ? <span className="dock-t dock-countdown" role="timer" aria-live="off">Stops in {stopIn}s</span>
              : <span className="dock-t">{title}</span>}
          </button>
        )}
        {open && canJoin && (
          <button className={"dock-join" + (recording ? "" : " primary")} onClick={onJoin} disabled={busy}
            title={recording ? `Open ${focus?.title ?? "the call"}` : `Join ${focus?.title ?? "the call"} and record it`}>
            {!recording && <span className="mp-dot" aria-hidden="true" />}Join
          </button>
        )}
        {open && live?.phase === "saved" && live.savedMeetingId && !live.savedFolderName && !live.savedFilingDismissed && live.savedSuggestions?.[0] && (
          <button
            className="dock-join primary"
            disabled={busy}
            onClick={() => {
              const s = live.savedSuggestions![0]!;
              void call("meetings.fileSaved", {
                meetingId: live.savedMeetingId!,
                ...(s.folderID ? { folderId: s.folderID } : { newFolderName: s.name }),
              }).then(applyToday);
            }}
          >
            {live.savedSuggestions[0].name}?
          </button>
        )}
        {open && live?.phase === "saved" && live.savedFolderName && (
          <span className="dock-status">Filed · {live.savedFolderName}</span>
        )}
        {open && !recording && !processing && !canJoin && live?.phase !== "saved" && (
          <button className="dock-join primary" onClick={() => record(focus && (focusStatus === "now" || focusStatus === "soon") ? focus.id : undefined)} disabled={busy}>
            <span className="mp-dot" aria-hidden="true" />Record
          </button>
        )}
        {open && stopIn != null && (
          <button className="dock-join" onClick={keepRecording} disabled={busy} title="The meeting closed. Keep recording anyway.">Keep</button>
        )}
        {open && recording && (
          <button className="dock-stop" onClick={stop} disabled={busy}><span className="sq" aria-hidden="true" />Stop</button>
        )}
        <button
          className="dock-tab"
          aria-label={`Open notes for ${title}`}
          onKeyDown={(e) => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); setMode("panel"); } }}
        >
          <Hole level={recording ? Math.max(level.me, level.them, 0.05) : processing ? 0.3 : 0} active={recording} size={32} />
        </button>
      </div>
    </div>
  );
}

function DetectDock({ setMode, onDismissPrompt }: { setMode: (m: CompanionMode | "close") => void; onDismissPrompt: () => void }) {
  const { data, focus, focusStatus } = useMeetings();
  const live = data?.live;
  const matchingFocus = live?.phase !== "detecting" && focusStatus === "now" ? focus : undefined;
  const title = live?.title ?? matchingFocus?.title ?? "Meeting";
  return (
    <div className="dock-stack">
      <MeetingAvailableTooltip onDismiss={onDismissPrompt} autoFocus />
      <div className="dock-wrap">
        <div className="dock">
          <button
            className="dock-tab"
            aria-label={`Open notes for ${title}`}
            onClick={() => setMode("panel")}
          >
            <Hole level={0.22} active size={32} />
          </button>
        </div>
      </div>
    </div>
  );
}

/** The floating meeting companion (its own borderless panel, hidden from screen sharing). */
export function Companion() {
  const initial = new URLSearchParams(location.search).get("mode") as CompanionMode | null;
  const [mode, setModeState] = useState<CompanionMode>(initial ?? "dock");
  const [dismissedKeys, setDismissedKeys] = useState<Set<string>>(() => new Set());
  const [recordedEventIds, setRecordedEventIds] = useState<Set<string>>(() => new Set());
  const pageOpenedDetect = useRef(false);
  const { data, recording, focus, focusStatus, dismiss } = useMeetings();
  const live = data?.live;
  const processing = live?.phase === "processing";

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
  const meetingAvailable = !recording && !processing && (live?.phase === "detecting" || calendarNowAvailable);
  const promptKey = live?.phase === "detecting"
    ? `detect:${live.eventId ?? live.title ?? live.appName ?? ""}`
    : `event:${focus?.id ?? ""}`;
  const shouldShowDetect = meetingAvailable && !dismissedKeys.has(promptKey);

  useEffect(() => {
    const unsubscribe = onPush((e) => {
      if (e.name === "companion.mode") {
        if (e.payload.mode !== "detect") pageOpenedDetect.current = false;
        setModeState(e.payload.mode);
      }
    });
    // Listening now: ask the host to replay the current mode, which it may
    // have pushed before this listener existed.
    if (isNative) void call("app.ready").catch(() => undefined);
    return unsubscribe;
  }, []);

  const setMode = useCallback(async (m: CompanionMode | "close") => {
    if (m !== "detect") pageOpenedDetect.current = false;
    // Send the last note edit before the panel (and its editor) goes away.
    await notesDraft.flush();
    if (m !== "close") setModeState(m);
    if (isNative) call("companion.mode", { mode: m });
  }, []);

  useEffect(() => {
    if (mode === "dock" && shouldShowDetect) {
      pageOpenedDetect.current = true;
      void setMode("detect");
    } else if (
      mode === "detect" &&
      pageOpenedDetect.current &&
      data &&
      !recording &&
      !processing &&
      live?.phase !== "detecting" &&
      !meetingAvailable
    ) {
      pageOpenedDetect.current = false;
      void setMode("dock");
    }
  }, [mode, shouldShowDetect, data, recording, processing, live?.phase, meetingAvailable, setMode]);

  const handleDismissPrompt = useCallback(async () => {
    pageOpenedDetect.current = false;
    setDismissedKeys((prev) => {
      if (prev.has(promptKey)) return prev;
      const next = new Set(prev);
      next.add(promptKey);
      return next;
    });
    if (live?.phase === "detecting") {
      await dismiss();
    } else {
      await setMode("dock");
    }
  }, [promptKey, live?.phase, dismiss, setMode]);

  return (
    <>
      <div className={"companion-root mode-" + mode}>
        {mode === "panel"
          ? <MeetingPanel floating onMini={() => setMode("dock")} onClose={() => setMode("close")} />
          : mode === "detect"
            ? <DetectDock setMode={setMode} onDismissPrompt={handleDismissPrompt} />
            : <Dock open={mode === "dock-open"} setMode={setMode} />}
      </div>
    </>
  );
}
