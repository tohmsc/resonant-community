import { useEffect, useRef, useState } from "react";
import { Menu } from "@base-ui/react/menu";
import type { AskAnswer, AskRecipe } from "../bridge";
import { call, onPush } from "../bridge";
import { autoStopHeadline, autoStopLeft, clock, eventStatus, liveElapsed, notesDraft, relative, useMeetings, useMeetingsNow } from "../meetings";
import { isWindowsPlatform } from "../platform";
import { AIActivityBanner, AIStatusPill } from "./AIStatusPill";
import { BrandMark } from "./AppLogo";
import { Icons } from "./Icons";
import { FolderGlyph } from "./FolderEmoji";
import { micDescription, shortMicName } from "../micLabel";

// The meeting, opened up: what's happening, the one action that matters,
// your notes, and what's next today. Used as the window's right side panel
// and as the floating companion's panel mode.

export function Notes({ initial, disabled, session }: { initial: string; disabled: boolean; session: string | null }) {
  const [text, setText] = useState(() => notesDraft.latestForSession(session) ?? initial);
  const ref = useRef<HTMLTextAreaElement>(null);
  // Swift's copy is the shared one (the main window and the floating panel
  // both edit it). Follow it whenever this editor isn't being typed in and has
  // nothing unsent, so an edit made in the other window is never overwritten.
  useEffect(() => {
    const typingHere = document.activeElement === ref.current && notesDraft.pending;
    if (!typingHere) setText(initial);
  }, [initial]);
  useEffect(() => () => { notesDraft.flush(); }, []);
  const edit = (value: string) => {
    setText(value);
    notesDraft.set(value, session);
  };
  return (
    <textarea
      ref={ref}
      onBlur={() => { notesDraft.flush(); }}
      className="mp-notes"
      value={text}
      disabled={disabled}
      placeholder={disabled ? "Notes open when recording starts" : "Decisions, next steps, names…"}
      onChange={(e) => edit(e.target.value)}
      aria-label="Meeting notes"
    />
  );
}

const mmss = (s: number) => `${Math.floor(s / 60)}:${String(Math.floor(s % 60)).padStart(2, "0")}`;

/** Live Ask: #129's on-device Q&A over the live transcript, notes and bookmarks. Answers sit in cards with their sources. */
function LiveAsk() {
  const [recipes, setRecipes] = useState<AskRecipe[]>([]);
  const [answers, setAnswers] = useState<AskAnswer[]>([]);
  const [q, setQ] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => {
    const refresh = () => {
      call("meetings.recipes").then(setRecipes).catch(() => undefined);
    };
    refresh();
    return onPush((e) => {
      if (e.name === "meeting.changed") refresh();
    });
  }, []);
  const ask = async (params: { question?: string; recipe?: string }) => {
    setBusy(true); setError(null);
    try { const a = await call("meetings.ask", params); setAnswers((xs) => [a, ...xs]); setQ(""); }
    catch (e) { setError(e instanceof Error ? e.message : String(e)); }
    finally { setBusy(false); }
  };
  return (
    <div className="mp-sec">
      <span className="eyebrow">Ask</span>
      <div className="ask-recipes">
        {recipes.map((r) => <button key={r.id} className="mc-btn" disabled={busy} onClick={() => ask({ recipe: r.id })}>{r.title}</button>)}
      </div>
      <form className="ask-form" onSubmit={(e) => { e.preventDefault(); if (q.trim()) ask({ question: q }); }}>
        <input value={q} onChange={(e) => setQ(e.target.value)} placeholder="What did Sara say about pricing?" aria-label="Ask about this meeting" disabled={busy} />
        <button className="btn p sm" type="submit" disabled={busy || !q.trim()}>{busy ? "…" : "Ask"}</button>
      </form>
      {error && <p className="field-err" role="alert">{error}</p>}
      <div className="ask-answers" aria-live="polite">
        {answers.map((a, i) => (
          <article key={answers.length - i} className="ask-card">
            <h3>{a.question}{a.engine && <span className="ask-engine" title={`Answered by ${a.engine}`}><span className="sr-only">Answered by </span>{a.engine}</span>}</h3>
            <p>{a.answer}</p>
            {a.citations.length > 0 && (
              <ul className="ask-cites">
                {a.citations.map((c, j) => <li key={j}><span className="tabular">{mmss(c.seconds)}</span> {c.speaker}: “{c.excerpt}”</li>)}
              </ul>
            )}
          </article>
        ))}
      </div>
    </div>
  );
}

/** Which mic the meeting records, switchable mid-meeting. */
export function MicPicker({ side = "bottom" }: { side?: "top" | "bottom" } = {}) {
  const { data, selectMic } = useMeetings();
  const live = data?.live;
  if (!live?.micName) return null;
  const mics = live.mics ?? [];
  const isAuto = !live.micUid;
  const activeMicUid = live.activeMicUid ?? live.micUid ?? null;
  const detectedName = (activeMicUid ? mics.find((m) => m.uid === activeMicUid)?.name : null) ?? live.micName;
  const heard = micDescription(live.micName, live.systemAudio) ?? live.micName;
  const triggerLabel = isAuto
    ? `Microphone: Auto (Detected — ${heard}). Change microphone`
    : `Microphone: ${heard}. Change microphone`;
  return (
    <Menu.Root>
      <Menu.Trigger className="mp-mic" aria-label={triggerLabel} title={isAuto ? `Auto (Detected): ${heard}` : heard}>
        <Icons.dictation />
        <span className="ttl">{shortMicName(live.micName) ?? live.micName}</span>
        {live.systemAudio && <Icons.speaker />}
        {isAuto && <span className="mp-mic-auto">Auto</span>}
        <Icons.chevDown />
      </Menu.Trigger>
      <Menu.Portal>
        <Menu.Positioner side={side} align="start" sideOffset={4} collisionPadding={8}>
          <Menu.Popup className="menu">
            <Menu.Group>
              <Menu.GroupLabel className="menu-label">Meeting microphone</Menu.GroupLabel>
              <Menu.RadioGroup value={live.micUid ?? ""} onValueChange={(v: string) => selectMic(v || null)}>
                <Menu.RadioItem value="" className="mi" closeOnClick>
                  <span className="mi-check" aria-hidden="true">{isAuto && <Icons.check />}</span>
                  <span>Auto (Detected)</span>
                  {detectedName && <small>{detectedName}</small>}
                </Menu.RadioItem>
                {mics.map((m) => {
                  const isActivePhysical = activeMicUid === m.uid;
                  return (
                    <Menu.RadioItem key={m.uid} value={m.uid} className="mi" closeOnClick>
                      <span className="mi-check" aria-hidden="true">{live.micUid === m.uid && <Icons.check />}</span>
                      <span>{m.name}</span>
                      {isAuto && isActivePhysical && <small>Active</small>}
                    </Menu.RadioItem>
                  );
                })}
              </Menu.RadioGroup>
            </Menu.Group>
            <Menu.Separator className="msep" />
            <Menu.Item className="mi" onClick={() => call("meetings.audioSettings")}><span className="mi-check" aria-hidden="true" />Audio settings…</Menu.Item>
          </Menu.Popup>
        </Menu.Positioner>
      </Menu.Portal>
    </Menu.Root>
  );
}

export function MeetingPanel({ onClose, onMini, onOpenMcp, onOpenAISettings, floating = false }: { onClose: () => void; onMini?: () => void; onOpenMcp?: () => void; onOpenAISettings?: () => void; floating?: boolean }) {
  const { data, busy, actionError, recording, focus, focusStatus, record, continueMeeting, stop, join, dismiss, startRoom, togglePause, bookmark, keepRecording, applyToday } = useMeetings();
  const now = useMeetingsNow();
  const [marked, setMarked] = useState(false);
  useEffect(() => { if (!marked) return; const id = setTimeout(() => setMarked(false), 1600); return () => clearTimeout(id); }, [marked]);
  if (!data) return <aside className="mp" />;
  const live = data.live;
  const title = live?.title ?? focus?.title ?? "Meeting";
  const source = focus?.url ? { url: focus.url } : { appName: live?.appName ?? null };
  const later = data.events.filter((e) => e.id !== focus?.id && eventStatus(e, now) !== "past");

  let state: React.ReactNode;
  if (recording && live) {
    state = <><span className={"mc-rec" + (live.paused ? " paused" : "")} aria-hidden="true" /><span className="mp-time">{liveElapsed(live, now)}</span>{live.paused && <span className="mp-dim">Paused</span>}<MicPicker /></>;
  } else if (live?.phase === "processing") {
    state = <><span className="mc-dots"><i /><i /><i /></span><span className="mp-dim">Writing up</span></>;
  } else if (live?.phase === "error") {
    state = <span className="mp-dim">{isWindowsPlatform() ? "Transcription failed" : "Recording failed"}</span>;
  } else if (live?.phase === "detecting") {
    state = live.continuingMeetingId
      ? <span className="mp-dim">Rejoined “{live.continuingMeetingTitle ?? title}”</span>
      : <span className="mp-dim">Meeting detected{live.appName ? ` in ${live.appName}` : ""}</span>;
  } else if (focus) {
    state = <span className="mp-dim">{focusStatus === "now" ? "Started" : "Starts"} {relative(focus, now)} · {clock(focus.start)}–{clock(focus.end)}</span>;
  }

  return (
    <aside className={"mp" + (floating ? " floating" : "")} aria-label="Meeting">
      <header className="mp-h" data-drag>
        <span className="eyebrow">{recording ? "Recording" : live?.phase === "processing" ? "Processing" : "Meeting"}</span>
        <span className="mp-h-a">
          <AIStatusPill
            compact
            readOnly={floating}
            overrideLabel={floating ? (live?.aiEngineLabel ?? null) : null}
            overrideEngineId={floating ? (live?.aiEngineId ?? null) : null}
            onOpenSettings={floating ? undefined : onOpenAISettings}
          />
          {!floating && onOpenMcp && (
            <button className="btn g sm icon" onClick={onOpenMcp} aria-label="Connect AI apps (MCP)" data-tip="Connect AI apps (MCP)">
              <Icons.mcp />
            </button>
          )}
          {onMini && <button className="btn g sm icon" onClick={onMini} aria-label="Dock to the screen edge"><Icons.mini /></button>}
          <button className="btn g sm icon" onClick={onClose} aria-label="Close panel"><Icons.x /></button>
        </span>
      </header>

      <div className="mp-body">
        <div className="mp-title">
          <span className="mp-logo"><BrandMark source={source} size={20} fallback={<Icons.meeting />} /></span>
          <h2 className="h2">{title}</h2>
        </div>
        <div className="mp-state">{state}</div>

        <div className="mp-actions">
          {recording
            ? <>
                <button className="btn p" onClick={stop} disabled={busy}><span className="mp-sq" />Stop</button>
                <button className="btn s" onClick={togglePause} disabled={busy}>{live?.paused ? <><Icons.play />Resume</> : <><Icons.pause />Pause</>}</button>
                <button className="btn s icon mp-mark" onClick={async () => setMarked(await bookmark())} disabled={live?.paused} aria-label="Bookmark this moment" title="Bookmark this moment">
                  {marked ? <Icons.check /> : <Icons.bookmark />}
                </button>
                <span className="sr-only" role="status">{marked ? "Bookmarked" : ""}</span>
              </>
            : live?.phase === "error"
              ? <>
                  <button className="btn p" onClick={keepRecording} disabled={busy}>{isWindowsPlatform() ? "Retry transcription" : "Retry"}</button>
                  <button className="btn g" onClick={dismiss} disabled={busy}>Dismiss</button>
                </>
            : live?.phase === "detecting"
              ? live.continuingMeetingId
                ? <>
                    <button className="btn p" onClick={() => continueMeeting(live.continuingMeetingId!)} disabled={busy}><span className="mp-dot" />Continue</button>
                    <button className="btn s" onClick={() => record(undefined, { forceNew: true })} disabled={busy}>Start new</button>
                    {live.canStartRoomMode && <button className="btn s" onClick={startRoom} disabled={busy} title="In the room: record the microphone only">Mic only</button>}
                    <button className="btn g" onClick={dismiss} disabled={busy}>Not now</button>
                  </>
                : <>
                    <button className="btn p" onClick={() => record()} disabled={busy}><span className="mp-dot" />Record</button>
                    {live.canStartRoomMode && <button className="btn s" onClick={startRoom} disabled={busy} title="In the room: record the microphone only">Mic only</button>}
                    <button className="btn g" onClick={dismiss} disabled={busy}>Not now</button>
                  </>
            : live?.phase === "saved" && live.savedMeetingId
              ? <>
                  <button className="btn p" onClick={() => continueMeeting(live.savedMeetingId!)} disabled={busy}><span className="mp-dot" />Continue</button>
                  <button className="btn s" onClick={() => record(focus?.id, { forceNew: true })} disabled={busy}>New</button>
                </>
              : live?.phase !== "processing" && (
                  focus?.recordedMeetingId
                    ? <>
                        <button className="btn p" onClick={() => continueMeeting(focus.recordedMeetingId!)} disabled={busy}><span className="mp-dot" />Continue</button>
                        <button className="btn s" onClick={() => record(focus.id, { forceNew: true })} disabled={busy}>Start new</button>
                      </>
                    : <button className="btn p" onClick={() => record(focus?.id, !focus?.id && data.recentContinuable ? { forceNew: true } : undefined)} disabled={busy}><span className="mp-dot" />Record</button>
                )}
          {focus?.url && !recording && live?.phase !== "processing" && live?.phase !== "detecting" && live?.phase !== "error" && <button className="btn s" onClick={() => join(focus.id)}>Join</button>}
        </div>

        {actionError && <p className="mp-alert" role="alert">{actionError}</p>}

        {!live && data.recentContinuable && (
          <div className="mp-alert mp-continue-bar" role="region" aria-label="Continue recent meeting">
            <span className="ttl">
              {data.recentContinuable.interrupted ? "Interrupted: " : "Recent: "}
              <b>{data.recentContinuable.title}</b>
            </span>
            <button className="btn s sm" onClick={() => continueMeeting(data.recentContinuable!.id)} disabled={busy}>
              <span className="mp-dot" aria-hidden="true" />Continue
            </button>
          </div>
        )}

        {recording && autoStopLeft(live, now) != null && (
          <div className="mp-alert mp-autostop" role="status">
            <span>{autoStopHeadline(live)}. Recording stops in <b className="mp-count">{autoStopLeft(live, now)}s</b>.</span>
            <button className="btn s sm" onClick={keepRecording} disabled={busy}>Keep recording</button>
          </div>
        )}
        {live?.phase === "saved" && live.savedMeetingId && (
          <SavedMeetingFilingBar key={live.savedMeetingId} live={live} applyToday={applyToday} />
        )}

        {(live?.audioHealth || live?.error) && <p className="mp-alert">{live.error ?? live.audioHealth}</p>}

        {live?.processing?.length ? (
          <AIActivityBanner
            active
            title={live.status ?? "Writing up meeting notes"}
            engineLabel={live.aiEngineLabel}
            engineId={live.aiEngineId}
            phases={live.processing}
            onSwitchEngine={floating ? undefined : onOpenAISettings}
          />
        ) : (
          <div className="mp-sec">
            <span className="eyebrow">Notes</span>
            {/* Keyed by recording: a new one starts a fresh editor, never the last one's text. */}
            <Notes key={live?.startedAt ?? "idle"} initial={live?.notes ?? ""} disabled={!recording || busy} session={live?.startedAt ?? null} />
          </div>
        )}

        {recording && <LiveAsk />}

        {later.length > 0 && (
          <div className="mp-sec">
            <span className="eyebrow">Later today</span>
            {later.slice(0, 4).map((ev) => (
              <div className="mp-ev" key={ev.id} data-ctx="calendar-event" data-ctx-id={ev.id}>
                <span className="tabular">{clock(ev.start)}</span>
                <BrandMark source={{ url: ev.url }} size={14} fallback={<Icons.meeting />} />
                <span className="ttl">{ev.title}</span>
              </div>
            ))}
          </div>
        )}
      </div>
      {floating && <footer className="mp-f">Hidden from screen sharing</footer>}
    </aside>
  );
}

function SavedMeetingFilingBar({
  live,
  applyToday,
}: {
  live: NonNullable<ReturnType<typeof useMeetings>["data"]>["live"];
  applyToday: ReturnType<typeof useMeetings>["applyToday"];
}) {
  const [busy, setBusy] = useState(false);
  const [ruleAdded, setRuleAdded] = useState(false);
  if (!live || !live.savedMeetingId) return null;

  const suggestion = live.savedSuggestions?.[0];
  const folders = live.savedFolders ?? [];

  if (live.savedFolderName) {
    return (
      <div className="mp-alert mp-file-bar" role="status">
        <FolderGlyph emoji={folders.find((f) => f.id === live.savedFolderId)?.emoji} />
        <span>
          Filed to <b>{live.savedFolderName}</b>
          {live.savedFiledReason === "rule" ? " · by rule" : live.savedFiledReason === "series" ? " · by series" : ""}
        </span>
        {live.savedRuleCompanyHasOffer && live.savedCompanyId && live.savedCompanyName && !ruleAdded ? (
          <button
            type="button"
            className="mc-btn"
            disabled={busy}
            onClick={async () => {
              setBusy(true);
              try {
                const updated = await call("meetings.fileSaved", { meetingId: live.savedMeetingId!, createRuleCompanyId: live.savedCompanyId! });
                applyToday(updated);
                setRuleAdded(true);
              } finally {
                setBusy(false);
              }
            }}
          >
            Always file {live.savedCompanyName}
          </button>
        ) : folders.length > 0 ? (
          <Menu.Root>
            <Menu.Trigger className="btn g sm">Change<Icons.chevDown /></Menu.Trigger>
            <Menu.Portal>
              <Menu.Positioner side="bottom" align="end" sideOffset={4} collisionPadding={8}>
                <Menu.Popup className="menu">
                  {folders.map((f) => (
                    <Menu.Item
                      key={f.id}
                      className="mi"
                      onClick={() => void call("meetings.fileSaved", { meetingId: live.savedMeetingId!, folderId: f.id }).then(applyToday)}
                    >
                      <FolderGlyph emoji={f.emoji} />{f.name}
                    </Menu.Item>
                  ))}
                </Menu.Popup>
              </Menu.Positioner>
            </Menu.Portal>
          </Menu.Root>
        ) : null}
      </div>
    );
  }

  if (live.savedFilingDismissed || (!suggestion && folders.length === 0)) return null;

  return (
    <div className="mp-alert mp-file-bar">
      <Icons.folder />
      <span>{suggestion ? <><b>{suggestion.name}</b>?</> : "File to project?"}</span>
      {suggestion && (
        <button
          type="button"
          className="mc-btn"
          disabled={busy}
          onClick={async () => {
            setBusy(true);
            try {
              const updated = await call("meetings.fileSaved", {
                meetingId: live.savedMeetingId!,
                ...(suggestion.folderID ? { folderId: suggestion.folderID } : { newFolderName: suggestion.name }),
              });
              applyToday(updated);
            } finally {
              setBusy(false);
            }
          }}
        >
          Yes
        </button>
      )}
      {folders.length > 0 && (
        <Menu.Root>
          <Menu.Trigger className="btn g sm">{suggestion ? "Other" : "Choose"}<Icons.chevDown /></Menu.Trigger>
          <Menu.Portal>
            <Menu.Positioner side="bottom" align="end" sideOffset={4} collisionPadding={8}>
              <Menu.Popup className="menu">
                {folders.map((f) => (
                  <Menu.Item
                    key={f.id}
                    className="mi"
                    onClick={() => void call("meetings.fileSaved", { meetingId: live.savedMeetingId!, folderId: f.id }).then(applyToday)}
                  >
                    <FolderGlyph emoji={f.emoji} />{f.name}
                  </Menu.Item>
                ))}
              </Menu.Popup>
            </Menu.Positioner>
          </Menu.Portal>
        </Menu.Root>
      )}
      <button
        type="button"
        className="md-ia"
        aria-label="Dismiss filing suggestion"
        disabled={busy}
        onClick={async () => {
          setBusy(true);
          try {
            const updated = await call("meetings.fileSaved", { meetingId: live.savedMeetingId!, dismiss: true });
            applyToday(updated);
          } finally {
            setBusy(false);
          }
        }}
      >
        <Icons.x />
      </button>
    </div>
  );
}
