import { useEffect, useRef, useState } from "react";
import { Popover } from "@base-ui/react/popover";
import { Tooltip } from "@base-ui/react/tooltip";
import { call, type AudioSource } from "../bridge";
import { autoStopHeadline, autoStopLeft, clock, elapsed, eventStatus, liveElapsed, relative, useMeetings, useMeetingsNow } from "../meetings";
import { isWindowsPlatform } from "../platform";
import { BrandMark } from "./AppLogo";
import { Icons } from "./Icons";
import { MicPicker, Notes } from "./MeetingPanel";

// Top-centre controller: one pill that answers "what's my recording situation?"
// and starts or stops anything right there — a meeting (calendar event or
// room), a quick memo, or the live controls of a meeting in progress. Click it
// for today's schedule; while a meeting records, the popover holds its notes,
// mic, pause, bookmark and stop, so nothing needs a side panel.

const plural = new Intl.PluralRules();
const meetingCount = (n: number) => (n === 0 ? "" : `${n} ${plural.select(n) === "one" ? "meeting" : "meetings"}`);

function Tip({ label, children }: { label: string; children: React.ReactElement }) {
  return (
    <Tooltip.Root>
      {/* Enforced by WebUI/src/__tests__/ui-invariants.test.ts and scripts/check_repo_invariants.py: tooltips show instantly with delay={0}. */}
      <Tooltip.Trigger render={children} delay={0} />
      <Tooltip.Portal>
        <Tooltip.Positioner side="bottom" align="center" sideOffset={8}>
          <Tooltip.Popup className="tip">{label}</Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}

/** The pill's main area: opens the live call's notes when there is one to open, else the popover. */
function PillMain({ onOpenNotes, recording, children }: { onOpenNotes?: () => void; recording: boolean; children: React.ReactNode }) {
  if (onOpenNotes) {
    return (
      <button className="mc-main" type="button" onClick={onOpenNotes} aria-describedby="mc-hint" data-tip="Open recording notes">
        {children}
        <span id="mc-hint" hidden>Opens the recording notes</span>
      </button>
    );
  }
  return (
    <Popover.Trigger className="mc-main" aria-haspopup="dialog" aria-describedby="mc-hint">
      {children}
      <span id="mc-hint" hidden>{recording ? "Opens live meeting controls" : "Opens today’s meetings"}</span>
    </Popover.Trigger>
  );
}

export function MeetingController({
  onOpenMeetings,
  onOpenLiveMeeting,
  audioRecording = false,
  audioSource = null,
  audioStartedAt = null, onError,
}: {
  onOpenMeetings?: () => void;
  /** Opens the notes of the meeting being recorded. */
  onOpenLiveMeeting?: () => void;
  /** Dictation/memo/command capture state from home.snapshot + recording.changed. */
  audioRecording?: boolean;
  audioSource?: AudioSource | null;
  audioStartedAt?: string | null; onError?: (message: string) => void;
}) {
  const { data, busy, actionError, statusNow, recording, focus, focusStatus, record, continueMeeting, stop, join, dismiss, startRoom, togglePause, bookmark, keepRecording } = useMeetings();
  const now = useMeetingsNow();
  const [open, setOpen] = useState(() => new URLSearchParams(location.search).get("meetings") === "open");
  const [memoBusy, setMemoBusy] = useState(false);
  const [memoError, setMemoError] = useState<string | null>(null);
  const [marked, setMarked] = useState(false);
  const [tick, setTick] = useState(() => Date.now());
  const popRef = useRef<HTMLDivElement>(null);
  const pillRef = useRef<HTMLDivElement>(null);

  const memoOn = audioRecording && audioSource === "memo";
  useEffect(() => {
    if (!memoOn) return;
    const id = setInterval(() => setTick(Date.now()), 500);
    return () => clearInterval(id);
  }, [memoOn]);
  useEffect(() => { if (!marked) return; const id = setTimeout(() => setMarked(false), 1600); return () => clearTimeout(id); }, [marked]);
  useEffect(() => { if (!memoError) return; const id = setTimeout(() => setMemoError(null), 4000); return () => clearTimeout(id); }, [memoError]);

  if (!data) return <div className="mc-slot" data-drag />;
  const live = data.live;
  const events = data.events;
  const processing = live?.phase === "processing";
  const winError = isWindowsPlatform() && live?.phase === "error";

  const startMemo = async () => {
    setMemoBusy(true);
    setMemoError(null);
    try { await call("memo.record"); } catch (e) { setMemoError(e instanceof Error ? e.message : String(e)); } finally { setMemoBusy(false); }
  };
  const stopMemo = async () => {
    setMemoBusy(true);
    try { await call("memo.stop"); } catch (e) { setMemoError(e instanceof Error ? e.message : String(e)); } finally { setMemoBusy(false); }
  };
  const doBookmark = async () => setMarked(await bookmark());
  const focusNotes = () => { popRef.current?.querySelector<HTMLTextAreaElement>("textarea")?.focus(); };

  /** One click each: record/continue a meeting (the current event when there is one) or a memo. */
  const recordPair = (eventId?: string, recordedMeetingId?: string | null) => (
    <>
      {recordedMeetingId ? (
        <button className="mc-btn rec" onClick={() => continueMeeting(recordedMeetingId)} disabled={busy || memoBusy} aria-label={`Continue ${focus?.title ?? "meeting"}`}>
          <span className="dot" />Continue
        </button>
      ) : (
        <button className="mc-btn rec" onClick={() => record(eventId, !eventId && data?.recentContinuable ? { forceNew: true } : undefined)} disabled={busy || memoBusy} aria-label={eventId ? `Record ${focus?.title ?? "meeting"}` : "Record a meeting"}>
          <span className="dot" />Record
        </button>
      )}
      <Tip label="Record a memo">
        <button className="mc-btn icon" onClick={startMemo} disabled={busy || memoBusy || audioRecording} aria-label="Record a memo">
          <Icons.memo />
        </button>
      </Tip>
    </>
  );

  let body: React.ReactNode;
  let action: React.ReactNode = null;

  if (live && (live.phase === "recording" || live.phase === "starting")) {
    body = (
      <>
        <span className={"mc-rec" + (live.paused ? " paused" : "")} aria-hidden="true" />
        <span className="mc-time">{liveElapsed(live, now)}</span>
        <span className="mc-title">{live.title ?? "Meeting"}</span>
        {live.paused && <span className="mc-meta">Paused</span>}
      </>
    );
    action = (
      <>
        <Tip label={live.paused ? "Resume" : "Pause"}>
          <button className="mc-btn icon" onClick={togglePause} disabled={busy} aria-label={live.paused ? "Resume recording" : "Pause recording"}>
            {live.paused ? <Icons.play /> : <Icons.pause />}
          </button>
        </Tip>
        <button className="mc-btn stop" onClick={stop} disabled={busy} aria-label="Stop recording"><span className="sq" />Stop</button>
      </>
    );
  } else if (memoOn) {
    body = (
      <>
        <span className="mc-rec" aria-hidden="true" />
        <span className="mc-time">{audioStartedAt ? elapsed(audioStartedAt, tick) : "0:00"}</span>
        <span className="mc-title">Recording memo</span>
      </>
    );
    action = <button className="mc-btn stop" onClick={stopMemo} disabled={memoBusy} aria-label="Stop memo"><span className="sq" />Stop</button>;
  } else if (processing) {
    body = <><span className="mc-dots" aria-hidden="true"><i /><i /><i /></span><span className="mc-title">Writing up {live?.title ?? "the meeting"}</span></>;
  } else if (live?.phase === "error") {
    body = <><BrandMark source={{ appName: live.appName }} size={14} fallback={<Icons.meeting />} /><span className="mc-title">{live.title ?? "Meeting"}</span><span className="mc-meta">failed</span></>;
    action = (
      <>
        <button className="mc-btn" onClick={keepRecording} disabled={busy}>Retry</button>
        <button className="mc-btn" onClick={dismiss} disabled={busy}>Dismiss</button>
      </>
    );
  } else if (live?.phase === "detecting") {
    const continuing = Boolean(live.continuingMeetingId);
    body = (
      <>
        <BrandMark source={{ appName: live.appName }} size={14} fallback={<Icons.meeting />} />
        <span className="mc-title">{continuing ? (live.continuingMeetingTitle ?? live.title ?? "Meeting") : (live.title ?? "Meeting detected")}</span>
        <span className="mc-meta">{continuing ? "rejoined" : "detected"}</span>
      </>
    );
    action = continuing
      ? <button className="mc-btn rec" onClick={() => continueMeeting(live.continuingMeetingId!)} disabled={busy}><span className="dot" />Continue</button>
      : <button className="mc-btn rec" onClick={() => record()} disabled={busy}><span className="dot" />Record</button>;
  } else if (focus && (focusStatus === "now" || focusStatus === "soon")) {
    body = (
      <>
        <BrandMark source={{ url: focus.url }} size={14} fallback={<Icons.meeting />} />
        <span className="mc-title">{focus.title}</span>
        <span className="mc-meta">{relative(focus, statusNow)}</span>
      </>
    );
    action = (
      <>
        {focus.url && <button className="mc-btn" onClick={() => join(focus.id)}>Join</button>}
        {recordPair(focus.id, focus.recordedMeetingId)}
      </>
    );
  } else if (focus) {
    body = <><span className="mc-meta">Next</span><span className="mc-time">{clock(focus.start)}</span><span className="mc-title">{focus.title}</span></>;
    action = recordPair();
  } else {
    body = <><span className="mc-idle-ic" aria-hidden="true"><Icons.calendar /></span><span className="mc-meta">{data.calendarAccess ? "No more meetings today" : "Meetings"}</span></>;
    action = recordPair();
  }

  const openNotes = recording ? (onOpenLiveMeeting ?? onOpenMeetings) : undefined;
  const stopIn = recording ? autoStopLeft(live, now) : null;

  return (
    <div className="mc-slot" data-drag>
      <Popover.Root open={open} onOpenChange={setOpen}>
        <div ref={pillRef} className={"mc" + (recording || memoOn ? " is-rec" : "")}>
          <PillMain onOpenNotes={openNotes} recording={recording}>{body}</PillMain>
          {action && (
            <span className="mc-actions">
              {openNotes && (
                <Popover.Trigger className="mc-btn icon" aria-label="Live meeting controls" data-tip="Live controls and today’s meetings">
                  <Icons.chevDown />
                </Popover.Trigger>
              )}
              {action}
            </span>
          )}
        </div>
        {memoError && <span className="sr-only" role="alert">{memoError}</span>}
        {!open && actionError && <span className="sr-only" role="alert">{actionError}</span>}
        <Popover.Portal>
          <Popover.Positioner anchor={pillRef} side="bottom" align="center" sideOffset={8}>
            <Popover.Popup className="mc-pop" ref={popRef} initialFocus={(type) => (type === "keyboard" ? true : popRef.current)}>
              {recording && live && (
                <section className="mc-live" aria-label="Live meeting">
                  <div className="mc-live-h">
                    <span className={"mc-rec" + (live.paused ? " paused" : "")} aria-hidden="true" />
                    <span className="mc-live-t">{live.title ?? "Meeting"}</span>
                    <span className="mc-time">{liveElapsed(live, now)}</span>
                  </div>
                  <div className="mc-live-a">
                    <button className="btn s sm" onClick={togglePause} disabled={busy}>{live.paused ? <><Icons.play />Resume</> : <><Icons.pause />Pause</>}</button>
                    <button className="btn s sm" onClick={doBookmark} disabled={live.paused} aria-label="Bookmark this moment">{marked ? <><Icons.check />Marked</> : <><Icons.bookmark />Bookmark</>}</button>
                    <button className="btn s sm" onClick={focusNotes}><Icons.notes />Notes</button>
                    <span className="mc-live-sp" />
                    <button className="btn p sm" onClick={stop} disabled={busy}><span className="mp-sq" />Stop</button>
                  </div>
                  <span className="sr-only" role="status">{marked ? "Bookmarked" : ""}</span>
                  {stopIn != null && (
                    <div className="mp-alert mp-autostop" role="status">
                      <span>{autoStopHeadline(live)}. Recording stops in <b className="mp-count">{stopIn}s</b>.</span>
                      <button className="btn s sm" onClick={keepRecording} disabled={busy}>Keep recording</button>
                    </div>
                  )}
                  {(live.audioHealth || live.error) && <p className="mp-alert">{live.error ?? live.audioHealth}</p>}
                  <div className="mc-live-notes">
                    <div className="mc-live-nh"><span className="eyebrow">Notes</span><MicPicker /></div>
                    <Notes key={live.startedAt ?? "idle"} initial={live.notes ?? ""} disabled={busy} session={live.startedAt ?? null} />
                  </div>
                </section>
              )}
              {live?.phase === "detecting" && (
                <section className="mc-live" aria-label="Detected meeting">
                  <div className="mc-live-h">
                    <span className="mc-live-t">{live.continuingMeetingId ? (live.continuingMeetingTitle ?? live.title ?? "Meeting") : (live.title ?? "Meeting detected")}</span>
                    <span className="mc-meta">{live.continuingMeetingId ? "rejoined" : (live.appName ?? "")}</span>
                  </div>
                  <div className="mc-live-a">
                    {live.continuingMeetingId ? (
                      <>
                        <button className="btn p sm" onClick={() => continueMeeting(live.continuingMeetingId!)} disabled={busy}><span className="mp-dot" />Continue</button>
                        <button className="btn s sm" onClick={() => record(undefined, { forceNew: true })} disabled={busy}>Start new</button>
                      </>
                    ) : (
                      <button className="btn p sm" onClick={() => record()} disabled={busy}><span className="mp-dot" />Record</button>
                    )}
                    {live.canStartRoomMode && <button className="btn s sm" onClick={startRoom} disabled={busy}>Mic only</button>}
                    <button className="btn g sm" onClick={dismiss} disabled={busy}>Not now</button>
                  </div>
                </section>
              )}
              {winError && live && (
                <section className="mc-live" aria-label="Failed meeting">
                  <div className="mc-live-h">
                    <span className="mc-live-t">{live.title ?? "Meeting"}</span>
                    <span className="mc-meta">failed</span>
                  </div>
                  {live.error && <p className="mp-alert">{live.error}</p>}
                  <div className="mc-live-a">
                    <button className="btn p sm" onClick={() => { setOpen(false); void keepRecording(); }} disabled={busy}>Retry</button>
                    <button className="btn g sm" onClick={() => { setOpen(false); void dismiss(); }} disabled={busy}>Dismiss</button>
                  </div>
                </section>
              )}
              {!recording && !processing && !winError && live?.phase !== "detecting" && data.recentContinuable && (
                <div className="mp-alert mp-continue-bar" role="region" aria-label="Continue recent meeting">
                  <span className="ttl">
                    {data.recentContinuable.interrupted ? "Interrupted: " : "Recent: "}
                    <b>{data.recentContinuable.title}</b>
                  </span>
                  <button
                    className="btn s sm"
                    onClick={() => {
                      void continueMeeting(data.recentContinuable!.id).then((err) => {
                        if (!err) setOpen(false);
                      });
                    }}
                    disabled={busy}
                  >
                    <span className="mp-dot" aria-hidden="true" />Continue
                  </button>
                </div>
              )}
              {actionError && <p className="mp-alert" role="alert">{actionError}</p>}
              <div className="mc-pop-h">
                <span className="eyebrow">Today</span>
                <span className="eyebrow">{meetingCount(events.length)}</span>
              </div>
              {!data.calendarAccess && <p className="mc-empty">Connect your calendar in Settings to see meetings here.</p>}
              {data.calendarAccess && events.length === 0 && <p className="mc-empty">Nothing on your calendar today.</p>}
              <div className="mc-list">
                {events.map((ev) => {
                  const st = eventStatus(ev, statusNow);
                  const canContinueEvent = Boolean(ev.recordedMeetingId);
                  return (
                    <div key={ev.id} className={"mc-ev " + st} data-ctx="calendar-event" data-ctx-id={ev.id}>
                      <span className="mc-ev-t">{clock(ev.start)}<br /><span>{clock(ev.end)}</span></span>
                      <span className="mc-ev-k"><BrandMark source={{ url: ev.url }} size={16} fallback={<Icons.meeting />} /></span>
                      <span className="mc-ev-w">
                        <span className="ttl">{ev.title}</span>
                        <span className="sub">{st === "now" ? "Now" : st === "past" ? "Ended" : relative(ev, statusNow)}{ev.attendees > 1 ? ` · ${ev.attendees} people` : ""}</span>
                      </span>
                      {(st !== "past" || canContinueEvent) && !winError && (
                        <span className={"mc-ev-a" + (st === "now" || st === "soon" ? " show" : "")}>
                          {st !== "past" && ev.url && <button className="mc-btn" onClick={() => join(ev.id)}>Join</button>}
                          {!recording && (canContinueEvent ? (
                            <>
                              <button
                                className="mc-btn rec"
                                onClick={() => {
                                  void continueMeeting(ev.recordedMeetingId!).then((err) => {
                                    if (!err) setOpen(false);
                                  });
                                }}
                                disabled={busy}
                              >
                                <span className="dot" />Continue
                              </button>
                              <button className="mc-btn" onClick={() => { setOpen(false); void record(ev.id, { forceNew: true }); }} disabled={busy}>New</button>
                            </>
                          ) : (
                            <button className="mc-btn rec" onClick={() => record(ev.id)} disabled={busy}>
                              <span className="dot" />Record
                            </button>
                          ))}
                        </span>
                      )}
                    </div>
                  );
                })}
              </div>
              <div className="mc-pop-f">
                <span className="mc-pop-fl">
                  {!recording && !processing && !winError && <button className="btn g sm" onClick={() => { setOpen(false); void record(); }} disabled={busy}><span className="mc-rec small" />Record meeting</button>}
                  {!recording && !memoOn && <button className="btn g sm" onClick={() => { setOpen(false); void startMemo(); }} disabled={memoBusy || audioRecording}><Icons.memo />Record memo</button>}
                  {memoOn && <button className="btn g sm" onClick={() => { setOpen(false); void stopMemo(); }} disabled={memoBusy}><span className="mp-sq" />Stop memo</button>}
                  {!recording && <button className="btn g sm" onClick={() => { setOpen(false); void call("meetings.importAudio").catch((e: unknown) => { const msg = e instanceof Error ? e.message : String(e); if (onError) onError(msg); else setMemoError(msg); }); }} disabled={busy}>Import audio…</button>}
                </span>
                {onOpenMeetings && <button className="btn g sm" onClick={() => { setOpen(false); onOpenMeetings(); }}>All meetings<Icons.chev /></button>}
              </div>
            </Popover.Popup>
          </Popover.Positioner>
        </Popover.Portal>
      </Popover.Root>
    </div>
  );
}
