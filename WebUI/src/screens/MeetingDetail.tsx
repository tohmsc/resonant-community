import { Fragment, useCallback, useEffect, useId, useMemo, useRef, useState, type ReactNode } from "react";
import { Tabs } from "@base-ui/react/tabs";
import { Tooltip } from "@base-ui/react/tooltip";
import { call, onPush, type AskAnswer, type FeedItem, type FolderSummary, type MeetingDetail } from "../bridge";
import { Icons } from "../components/Icons";
import { BrandMark } from "../components/AppLogo";
import { PersonFace } from "../components/PersonFace";
import { ItemMenu } from "../components/Organize";
import "./meeting-detail.css";

// The meeting page: a compact header (when, how long, on what, who), then Notes
// and Transcript as tabs in a scrolling document, and a chat dock pinned under
// it for asking about the meeting. The dock never scrolls with the document and
// never covers it: the document ends where the dock begins.

type Tab = "notes" | "transcript";

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

const dayFmt = new Intl.DateTimeFormat(undefined, { weekday: "short", month: "short", day: "numeric" });
const dayYearFmt = new Intl.DateTimeFormat(undefined, { weekday: "short", month: "short", day: "numeric", year: "numeric" });
const timeFmt = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" });
const replies = new Intl.PluralRules(undefined);

/** "Sat, Nov 28", with the year only when it isn't this year. */
const day = (d: Date) => (d.getFullYear() === new Date().getFullYear() ? dayFmt : dayYearFmt).format(d);
/** "1:58 – 2:39 PM": the locale's own range, so the shared AM/PM is said once. */
const timeRange = (a: Date, b: Date | null) => (b && b.getTime() > a.getTime() ? timeFmt.formatRange(a, b) : timeFmt.format(a));
const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches;

function span(s: number): string {
  if (s < 60) return `${s}s`;
  const m = Math.round(s / 60);
  if (m < 60) return `${m} min`;
  const h = Math.floor(m / 60);
  return m % 60 ? `${h}h ${m % 60}m` : `${h}h`;
}

const stamp = (s: number) => {
  const t = Math.max(0, Math.floor(s));
  const h = Math.floor(t / 3600), m = Math.floor((t % 3600) / 60), sec = t % 60;
  return h ? `${h}:${String(m).padStart(2, "0")}:${String(sec).padStart(2, "0")}` : `${m}:${String(sec).padStart(2, "0")}`;
};

// ── transcript ───────────────────────────────────────────────────────────

export interface Turn { speaker: string; time: string | null; text: string }

/** Parses "**Speaker** (m:ss) <!-- … -->\nwords" blocks. Imported transcripts
 *  that don't follow it come back as one unlabeled turn per paragraph. */
export function parseTranscript(md: string): Turn[] {
  const turns: Turn[] = [];
  const head = /^\*\*(.+?)\*\*\s*(?:\((\d+:\d{2}(?::\d{2})?)\))?\s*(?:<!--.*?-->)?\s*$/;
  let cur: Turn | null = null;
  for (const raw of md.split("\n")) {
    const line = raw.trimEnd();
    const m = head.exec(line.trim());
    if (m) {
      if (cur) turns.push(cur);
      cur = { speaker: m[1]!, time: m[2] ?? null, text: "" };
      continue;
    }
    if (!line.trim()) {
      if (cur && cur.speaker === "" && cur.text) { turns.push(cur); cur = null; }
      continue;
    }
    if (!cur) cur = { speaker: "", time: null, text: "" };
    cur.text += (cur.text ? " " : "") + line.trim();
  }
  if (cur && (cur.text || cur.speaker)) turns.push(cur);
  return turns.filter((t) => t.text);
}

/** "m:ss" or "h:mm:ss" to seconds. */
export function turnSeconds(time: string | null): number | null {
  if (!time) return null;
  const parts = time.split(":").map(Number);
  if (parts.some((n) => Number.isNaN(n))) return null;
  return parts.reduce((acc, n) => acc * 60 + n, 0);
}

// ── tiny markdown (headings, bullets, checkboxes, bold) ──────────────────

/** Bold, plus `[m:ss]` stamps as buttons into the transcript when `onStamp` is given (Ask answers). */
function inline(text: string, onStamp?: (s: number) => void): ReactNode[] {
  return text.split(/(\*\*[^*]+\*\*|\[\d+:\d{2}(?::\d{2})?\])/g).map((part, i) => {
    if (part.startsWith("**") && part.endsWith("**")) return <b key={i}>{part.slice(2, -2)}</b>;
    const at = /^\[(\d+:\d{2}(?::\d{2})?)\]$/.exec(part);
    const sec = at ? turnSeconds(at[1]!) : null;
    if (at && onStamp && sec != null) {
      return <button key={i} type="button" className="md-ts md-cite" onClick={() => onStamp(sec)} aria-label={`${at[1]}, show in transcript`}>{at[1]}</button>;
    }
    return <Fragment key={i}>{part}</Fragment>;
  });
}

function Markdown({ text, onStamp }: { text: string; onStamp?: (s: number) => void }) {
  const blocks: ReactNode[] = [];
  let list: ReactNode[] = [];
  const flush = () => { if (list.length) { blocks.push(<ul key={blocks.length}>{list}</ul>); list = []; } };
  text.split("\n").forEach((raw, i) => {
    const line = raw.trim();
    if (!line) { flush(); return; }
    const h = /^(#{1,4})\s+(.*)$/.exec(line);
    if (h) { flush(); blocks.push(<h3 key={`h${i}`}>{inline(h[2]!, onStamp)}</h3>); return; }
    const box = /^[-*+]\s+\[([ xX])\]\s+(.*)$/.exec(line);
    if (box) { list.push(<li key={i} className={"md-check" + (box[1] !== " " ? " done" : "")}><span className="md-box" aria-hidden="true">{box[1] !== " " && <Icons.check />}</span><span>{inline(box[2]!, onStamp)}</span></li>); return; }
    const li = /^(?:[-*+•]|\d+[.)])\s+(.*)$/.exec(line);
    if (li) { list.push(<li key={i}>{inline(li[1]!, onStamp)}</li>); return; }
    flush();
    blocks.push(<p key={`p${i}`}>{inline(line, onStamp)}</p>);
  });
  flush();
  return <div className="md">{blocks}</div>;
}

function ArrowOut() {
  return <svg className="ico" viewBox="0 0 12 12" width={10} height={10} fill="none" stroke="currentColor" strokeWidth={1.4} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M4 3h5v5M8.5 3.5 3 9" /></svg>;
}

/** A quiet icon button with its name on hover (the page's secondary actions). */
function IconAction({ label, onClick, danger, children }: { label: string; onClick: () => void; danger?: boolean; children: ReactNode }) {
  return (
    <Tooltip.Root>
      <Tooltip.Trigger render={<button type="button" className={"md-ia" + (danger ? " danger" : "")} aria-label={label} onClick={onClick}>{children}</button>} />
      <Tooltip.Portal>
        <Tooltip.Positioner side="bottom" sideOffset={6}><Tooltip.Popup className="tip">{label}</Tooltip.Popup></Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}


// ── page ─────────────────────────────────────────────────────────────────

export function MeetingDetailScreen({ id, item, folders, backLabel, onBack, onOpenPerson, onNewFolder, onEditTags, onDelete, onOpenSettings }: {
  id: string;
  /** The feed row, for the folder/tag menu. */
  item: FeedItem | undefined;
  folders: FolderSummary[];
  backLabel: string;
  onBack: () => void;
  onOpenPerson: (key: string) => void;
  onNewFolder: (it: FeedItem) => void;
  onEditTags: (it: FeedItem) => void;
  onDelete: (it: FeedItem) => void;
  /** Settings › Meetings. */
  onOpenSettings?: () => void;
}) {
  const [m, setM] = useState<MeetingDetail | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [tab, setTab] = useState<Tab>("notes");
  const [query, setQuery] = useState("");
  const [details, setDetails] = useState(false);
  // A moment to show in the transcript (from an action item, bookmark or answer).
  const [jumpTo, setJumpTo] = useState<number | null>(null);
  const [flash, setFlash] = useState<number | null>(null);
  const [copied, setCopied] = useState<string | null>(null);
  const detailSeq = useRef(0);
  // The document scrolls on its own; the chat dock below it stays put.
  const scroller = useRef<HTMLDivElement>(null);
  const flashTimer = useRef<number | null>(null);
  const detailsId = useId();

  const load = useCallback(() => {
    const n = ++detailSeq.current;
    const reqId = id;
    return call("meetings.detail", { id: reqId })
      .then((d) => {
        if (n !== detailSeq.current || d.id !== reqId) return;
        setM(d);
        setError(null);
      })
      .catch((e) => {
        if (n === detailSeq.current) setError(errorText(e));
      });
  }, [id]);

  useEffect(() => {
    if (flashTimer.current != null) { clearTimeout(flashTimer.current); flashTimer.current = null; }
    setM(null); setError(null); setTab("notes"); setQuery(""); setDetails(false); setFlash(null);
    if (scroller.current) scroller.current.scrollTop = 0;
    void load();
    const unsub = onPush((e) => { if (e.name === "feed.changed") void load(); });
    return () => {
      detailSeq.current += 1;
      if (flashTimer.current != null) { clearTimeout(flashTimer.current); flashTimer.current = null; }
      unsub();
    };
  }, [load]);

  useEffect(() => {
    if (!copied) return;
    const t = setTimeout(() => setCopied(null), 1400);
    return () => clearTimeout(t);
  }, [copied]);

  // A meeting with nothing written up yet opens on what was said.
  const hasNotes = !!m && !!(m.summary || m.enhancedNotes || m.userNotes || m.postMeetingNotes || m.actionItems.length || m.bookmarks.length);
  useEffect(() => { if (m && !hasNotes && m.transcript) setTab("transcript"); }, [m, hasNotes]);

  const turns = useMemo(() => (m?.transcript ? parseTranscript(m.transcript) : []), [m?.transcript]);
  const q = query.trim().toLowerCase();
  const shownTurns = q ? turns.filter((t) => t.text.toLowerCase().includes(q) || t.speaker.toLowerCase().includes(q)) : turns;
  const speakers = useMemo(() => [...new Set(turns.map((t) => t.speaker).filter(Boolean))], [turns]);

  // Scroll to the turn that holds the moment (the last one starting at or before
  // it), centred in the document's own scroll area so it sits clear of the dock.
  useEffect(() => {
    if (jumpTo == null || tab !== "transcript" || q) return;
    let idx = -1;
    turns.forEach((t, k) => { const at = turnSeconds(t.time); if (at != null && at <= jumpTo + 1) idx = k; });
    setJumpTo(null);
    if (idx < 0) return;
    requestAnimationFrame(() => {
      const sc = scroller.current;
      const el = sc?.querySelector<HTMLElement>(`[data-turn="${idx}"]`);
      if (sc && el) {
        const r = el.getBoundingClientRect(), box = sc.getBoundingClientRect();
        const offset = r.height < sc.clientHeight - 32 ? (sc.clientHeight - r.height) / 2 : 16;
        sc.scrollTo({ top: Math.max(0, sc.scrollTop + r.top - box.top - offset), behavior: reducedMotion() ? "auto" : "smooth" });
      }
      setFlash(idx);
      if (flashTimer.current != null) clearTimeout(flashTimer.current);
      flashTimer.current = window.setTimeout(() => {
        flashTimer.current = null;
        setFlash((f) => (f === idx ? null : f));
      }, 1600);
    });
  }, [jumpTo, tab, q, turns]);

  const showAt = (sec: number) => { setTab("transcript"); setQuery(""); setJumpTo(sec); };

  const copy = async (what: string, text: string) => {
    const res = await call("clipboard.write", { text }).catch(() => null);
    if (res?.ok) setCopied(what);
  };

  const run = (p: Promise<unknown>) => p.catch((e) => setError(errorText(e)));

  if (error && !m) {
    return (
      <section className="md-shell">
        <div className="md-scroll" ref={scroller}>
          <div className="col md-page">
            <div className="md-top">
              <button className="scr-back" type="button" onClick={onBack}><Icons.back />{backLabel}</button>
            </div>
            <div className="scr-err" role="alert"><span>{error}</span><button className="btn g sm" type="button" onClick={load}>Retry</button></div>
          </div>
        </div>
      </section>
    );
  }

  const start = m ? new Date(m.scheduledStart ?? m.startedAt) : null;
  const recStart = m ? new Date(m.startedAt) : null;
  const recEnd = m?.endedAt ? new Date(m.endedAt) : m && recStart ? new Date(recStart.getTime() + m.durationSeconds * 1000) : null;
  const schedEnd = m?.scheduledEnd ? new Date(m.scheduledEnd) : null;
  const when = m && start ? timeRange(m.scheduledStart ? start : recStart!, schedEnd ?? recEnd) : "";
  const recorded = m && recStart ? timeRange(recStart, recEnd) : "";
  const notesText = m ? [m.summary, m.enhancedNotes, m.userNotes, m.postMeetingNotes].filter(Boolean).join("\n\n") : "";
  const calendar = m ? [m.calendarName, m.calendarAccount && m.calendarAccount !== m.calendarName ? m.calendarAccount : null].filter(Boolean).join(" · ") : "";
  const onWhat = m ? m.appName ?? (m.conferencingURL ? safeHost(m.conferencingURL) : null) : null;
  const hasDetails = !!m && !!(m.location || m.wordCount || m.isRecurring || calendar || m.canOpenInCalendar || m.canOpenInGoogle || (m.scheduledStart && recorded !== when));
  const people = m ? (m.people.length ? m.people : m.organizer ? [{ name: m.organizer, email: null }] : []) : [];

  return (
    <section className="md-shell" aria-busy={!m}>
      <div className="md-scroll" ref={scroller}>
        <div className="col md-page">
          <div className="md-top">
            <button className="scr-back" type="button" onClick={onBack}><Icons.back />{backLabel}</button>
            {m && (
              <span className="md-acts">
                {m.hasAudio && <IconAction label="Play audio" onClick={() => run(call("meetings.openAudio", { id }))}><Icons.play /></IconAction>}
                {m.transcript && <IconAction label="Show in Finder" onClick={() => run(call("meetings.revealFile", { id }))}><Icons.folder /></IconAction>}
                {item && <IconAction label="Delete meeting" danger onClick={() => onDelete(item)}><Icons.trash /></IconAction>}
                {item && <ItemMenu item={item} folders={folders} onNewFolder={() => onNewFolder(item)} onEditTags={() => onEditTags(item)} />}
                {onOpenSettings && <><span className="md-acts-sep" aria-hidden="true" /><IconAction label="Meeting settings" onClick={onOpenSettings}><Icons.gear /></IconAction></>}
              </span>
            )}
          </div>

          <header className="md-head">
            <h1 className="md-title">{m?.title ?? item?.title ?? "Meeting"}</h1>
            {m && start && (
              <p className="md-meta">
                <span><time dateTime={start.toISOString()}>{day(start)}</time><span className="md-sep" aria-hidden="true"> · </span>{when}</span>
                <span className="md-sep" aria-hidden="true">·</span>
                <span>{span(m.durationSeconds)}</span>
                {onWhat && (
                  <>
                    <span className="md-sep" aria-hidden="true">·</span>
                    <span className="md-on">
                      <BrandMark source={{ url: m.conferencingURL, appName: m.appName }} size={14} fallback={<Icons.meeting />} />
                      {onWhat}
                    </span>
                  </>
                )}
                {hasDetails && (
                  <button type="button" className="md-more" aria-expanded={details} aria-controls={detailsId} onClick={() => setDetails((d) => !d)}>
                    Details<Icons.chevDown />
                  </button>
                )}
              </p>
            )}
            {m && hasDetails && (
              <dl className="md-details" id={detailsId} hidden={!details}>
                {m.location && <div><dt>Where</dt><dd>{m.location}</dd></div>}
                {m.scheduledStart && recorded !== when && <div><dt>Recorded</dt><dd>{recorded}</dd></div>}
                {m.wordCount ? <div><dt>Transcript</dt><dd>{m.wordCount.toLocaleString()} words</dd></div> : null}
                {m.isRecurring && <div><dt>Repeats</dt><dd><Icons.repeat />Part of a recurring series</dd></div>}
                {(calendar || m.canOpenInCalendar || m.canOpenInGoogle) && (
                  <div>
                    <dt>Calendar</dt>
                    <dd>
                      {calendar && <span>{calendar}</span>}
                      {m.canOpenInCalendar && <button type="button" className="md-link" onClick={() => run(call("meetings.openInCalendar", { id, target: "calendar" }))}>Open in Calendar<ArrowOut /></button>}
                      {m.canOpenInGoogle && <button type="button" className="md-link" onClick={() => run(call("meetings.openInCalendar", { id, target: "google" }))}>Google Calendar<ArrowOut /></button>}
                    </dd>
                  </div>
                )}
              </dl>
            )}
            {people.length > 0 && m && (
              <ul className="md-people" aria-label="People">
                {people.map((p, i) => {
                  const key = (p.email?.toLowerCase() ?? p.name?.toLowerCase()) || "";
                  const organizer = !!m.organizer && (p.name === m.organizer || (!!p.email && p.email.split("@")[0] === m.organizer));
                  return (
                    <li key={i}>
                      <button type="button" className="md-pill" onClick={() => key && onOpenPerson(key)} title={p.email ?? undefined}>
                        <PersonFace className="face md-face" name={p.name} email={p.email} letters={2} />
                        <span className="md-pill-n">{p.name ?? p.email?.split("@")[0]}</span>
                        {p.email && p.name && <span className="sr-only">, {p.email}</span>}
                        {organizer && <span className="md-pill-tag">Organizer</span>}
                      </button>
                    </li>
                  );
                })}
              </ul>
            )}

            {error && m && <p className="md-err" role="alert">{error}</p>}
          </header>

          {m && (
            <Tabs.Root className="md-tabs" value={tab} onValueChange={(v) => setTab(v as Tab)}>
              <div className="md-tabbar">
                <Tabs.List className="tabs">
                  <Tabs.Tab className="tab" value="notes">Notes</Tabs.Tab>
                  <Tabs.Tab className="tab" value="transcript">Transcript{turns.length ? <span className="tab-c">{turns.length}</span> : null}</Tabs.Tab>
                  <Tabs.Indicator className="tab-ind" />
                </Tabs.List>
                {tab === "notes" && notesText && (
                  <button className="btn g sm" type="button" onClick={() => copy("notes", notesText)}>
                    {copied === "notes" ? <><Icons.check />Copied</> : <><Icons.copy />Copy</>}
                  </button>
                )}
                {tab === "transcript" && turns.length > 0 && (
                  <span className="md-tools">
                    <label className="md-search">
                      <Icons.search />
                      <input type="search" value={query} onChange={(e) => setQuery(e.target.value)} onKeyDown={(e) => { if (e.key === "Escape" && query) { e.stopPropagation(); setQuery(""); } }} placeholder="Find in transcript" aria-label="Find in transcript" />
                      {q && <span className="md-count" aria-live="polite">{shownTurns.length}</span>}
                    </label>
                    <button className="btn g sm" type="button" onClick={() => copy("transcript", turns.map((t) => `${t.speaker ? `${t.speaker}${t.time ? ` (${t.time})` : ""}: ` : ""}${t.text}`).join("\n\n"))}>
                      {copied === "transcript" ? <><Icons.check />Copied</> : <><Icons.copy />Copy</>}
                    </button>
                  </span>
                )}
              </div>

              <Tabs.Panel value="notes" className="md-panel">
                {!hasNotes && <div className="empty">No notes for this meeting yet.{m.transcript ? " The transcript is under Transcript." : ""}</div>}
                {m.summary && (
                  <section className="md-sec">
                    <h2 className="md-h">Summary</h2>
                    <Markdown text={m.summary} />
                  </section>
                )}
                {m.enhancedNotes && (
                  <section className="md-sec">
                    {!/^\s*#/.test(m.enhancedNotes) && <h2 className="md-h">Notes</h2>}
                    <Markdown text={m.enhancedNotes} />
                  </section>
                )}
                {m.actionItems.length > 0 && (
                  <section className="md-sec">
                    <h2 className="md-h">Action items</h2>
                    <ul className="md-todos">
                      {m.actionItems.map((a, i) => (
                        <li key={i} className={a.done ? "done" : ""}>
                          <span className="md-box" aria-hidden="true">{a.done && <Icons.check />}</span>
                          <span className="md-todo-w">
                            <span className="md-todo-t">{a.text}</span>
                            {(a.owner || a.due) && <small>{[a.owner, a.due && `due ${a.due}`].filter(Boolean).join(" · ")}</small>}
                          </span>
                          {a.seconds != null && <button className="md-ts" type="button" onClick={() => showAt(a.seconds!)} title="Show in the transcript" aria-label={`${stamp(a.seconds)}, show in transcript`}>{stamp(a.seconds)}</button>}
                        </li>
                      ))}
                    </ul>
                  </section>
                )}
                {(m.userNotes || m.postMeetingNotes) && (
                  <section className="md-sec">
                    <h2 className="md-h">Your notes</h2>
                    {m.userNotes && <Markdown text={m.userNotes} />}
                    {m.postMeetingNotes && <Markdown text={m.postMeetingNotes} />}
                  </section>
                )}
                {m.bookmarks.length > 0 && (
                  <section className="md-sec">
                    <h2 className="md-h">Bookmarks</h2>
                    <ul className="md-marks">
                      {m.bookmarks.map((b, i) => <li key={i}>{turns.length ? <button className="md-ts" type="button" onClick={() => showAt(b.seconds)} title="Show in the transcript" aria-label={`${stamp(b.seconds)}, show in transcript`}>{stamp(b.seconds)}</button> : <span className="md-ts">{stamp(b.seconds)}</span>}{b.label}</li>)}
                    </ul>
                  </section>
                )}
              </Tabs.Panel>

              <Tabs.Panel value="transcript" className="md-panel">
                {!m.transcript && <div className="empty">No transcript was saved for this meeting.</div>}
                {m.transcript && shownTurns.length === 0 && <div className="empty">Nothing in the transcript matches “{query}”.</div>}
                <ol className="md-turns">
                  {shownTurns.map((t, i) => {
                    const same = !q && i > 0 && shownTurns[i - 1]!.speaker === t.speaker;
                    return (
                      <li key={i} data-turn={i} className={"md-turn" + (t.speaker === "You" || t.speaker === "Me" ? " me" : "") + (same ? " cont" : "") + (flash === i && !q ? " flash" : "")} data-speaker={speakers.indexOf(t.speaker) % 6}>
                        <span className="md-ts">{t.time}</span>
                        <b className="md-who">{same ? "" : t.speaker}</b>
                        <p>{q ? highlight(t.text, q) : t.text}</p>
                      </li>
                    );
                  })}
                </ol>
              </Tabs.Panel>
            </Tabs.Root>
          )}
        </div>
      </div>

      {m && m.id === id && m.transcript && (
        <div className="md-chat-dock">
          <div className="md-chat-inner">
            <MeetingAsk
              key={m.id}
              id={m.id}
              copied={copied}
              onCopy={copy}
              onCite={showAt}
            />
          </div>
        </div>
      )}
    </section>
  );
}

function safeHost(url: string): string | null {
  try { return new URL(url).host; } catch { return null; }
}

// ── ask about this meeting ───────────────────────────────────────────────

/** One-tap asks for a saved meeting (matching WebUIBridge.askRecipes in Swift). */
const ASK_RECIPES: { id: string; title: string }[] = [
  { id: "whatDidIMiss", title: "Quick Recap" },
  { id: "summarizeKeyDecisions", title: "Key Decisions" },
  { id: "extractActionItems", title: "Action Items" },
  { id: "objectionsAndRisks", title: "Risks & Blockers" },
];

type AskRequest = { params: { question?: string; recipe?: string }; label: string };

/** Grounded Q&A over this meeting's transcript and notes, as a chat pinned to
 *  the bottom of the page: answers read oldest to newest above the field, and
 *  every [m:ss] jumps to that turn in the transcript. */
function MeetingAsk({ id, onCite, onCopy, copied }: {
  id: string;
  onCite: (seconds: number) => void;
  onCopy: (what: string, text: string) => void;
  copied: string | null;
}) {
  const [q, setQ] = useState("");
  const [answers, setAnswers] = useState<(AskAnswer & { key: number })[]>([]);
  const [pending, setPending] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [empty, setEmpty] = useState(false);
  const [open, setOpen] = useState(true);
  const seq = useRef(0);
  const last = useRef<AskRequest | null>(null);
  const input = useRef<HTMLInputElement>(null);
  const thread = useRef<HTMLDivElement>(null);
  const uid = useId();
  const threadId = `${uid}-thread`, hintId = `${uid}-hint`, headId = `${uid}-h`;

  // Another meeting: invalidate in-flight Ask requests and start fresh.
  useEffect(() => {
    seq.current += 1;
    last.current = null;
    setAnswers([]);
    setQ("");
    setError(null);
    setPending(null);
    setEmpty(false);
    setOpen(true);
    return () => { seq.current += 1; };
  }, [id]);

  const active = answers.length > 0 || pending !== null || error !== null;

  // Keep the newest exchange in view: its start when it's taller than the
  // thread, otherwise the very bottom.
  useEffect(() => {
    const el = thread.current;
    if (!el || !open || !active) return;
    const newest = el.lastElementChild as HTMLElement | null;
    const top = newest ? Math.min(newest.offsetTop - 12, el.scrollHeight - el.clientHeight) : el.scrollHeight;
    el.scrollTo({ top, behavior: reducedMotion() ? "auto" : "smooth" });
  }, [answers.length, pending, error, open, active]);

  const ask = async (req: AskRequest) => {
    const n = ++seq.current;
    last.current = req;
    setPending(req.label); setError(null); setEmpty(false); setOpen(true);
    try {
      const a = await call("meetings.ask", { meetingId: id, ...req.params });
      if (n !== seq.current) return;
      setAnswers((xs) => [...xs, { ...a, key: n }]);
    } catch (e) {
      if (n === seq.current) setError(errorText(e));
    } finally {
      if (n === seq.current) setPending(null);
    }
  };

  const clear = () => {
    seq.current += 1;
    last.current = null;
    setAnswers([]); setPending(null); setError(null); setEmpty(false); setOpen(true);
    input.current?.focus();
  };

  const count = answers.length;
  const status = pending
    ? "Reading the transcript…"
    : error && count === 0
      ? "Couldn’t answer"
      : `${count} ${replies.select(count) === "one" ? "reply" : "replies"}`;
  const newest = answers[answers.length - 1];

  return (
    <section className="md-ask" aria-labelledby={headId}>
      <h2 className="sr-only" id={headId}>Ask about this meeting</h2>
      {/* One stable region for screen readers: what's happening, then what arrived. */}
      <p className="sr-only" role="status">{pending ? `Asking: ${pending}. Reading the transcript…` : error ? "" : newest ? `Answer ready: ${newest.question}` : ""}</p>

      {active && (
        <div
          className={"md-chat-panel" + (open ? " open" : "")}
          onKeyDown={(e) => { if (e.key === "Escape" && open && !e.defaultPrevented) { e.stopPropagation(); setOpen(false); input.current?.focus(); } }}
        >
          <div className="md-chat-bar">
            <p className="md-chat-h">
              {open ? <>Ask<span className="md-chat-n"> · {status}</span></> : <span className="md-chat-n">{status}</span>}
            </p>
            {open && (count > 0 || error !== null) && <button type="button" className="btn g sm" onClick={clear}>Clear</button>}
            <button type="button" className="btn g sm md-chat-toggle" aria-expanded={open} aria-controls={threadId} onClick={() => setOpen((o) => !o)}>
              {open ? "Hide" : "Show"}<Icons.chevDown />
            </button>
          </div>
          <div className="md-chat-thread" id={threadId} ref={thread} hidden={!open} tabIndex={0} role="region" aria-label="Answers">
            {answers.map((a) => (
              <article key={a.key} className="md-ans">
                <h3 className="md-q">{a.question}</h3>
                <Markdown text={a.answer} onStamp={onCite} />
                {a.citations.length > 0 && (
                  <div className="md-ans-src">
                    <h4 className="md-ans-src-h">Sources</h4>
                    <ol>
                      {a.citations.map((c, j) => (
                        <li key={j}>
                          <button type="button" className="md-ts md-cite" onClick={() => onCite(c.seconds)} aria-label={`${stamp(c.seconds)}, show in transcript`}>{stamp(c.seconds)}</button>
                          <b>{c.speaker}</b>
                          <q>{c.excerpt}</q>
                        </li>
                      ))}
                    </ol>
                  </div>
                )}
                <footer className="md-ans-f">
                  {a.engine && <span className="md-engine" title={`Answered by ${a.engine}`}><span className="sr-only">Answered by </span>{a.engine}</span>}
                  <IconAction label={copied === `ask-${a.key}` ? "Copied" : "Copy answer"} onClick={() => onCopy(`ask-${a.key}`, a.answer)}>
                    {copied === `ask-${a.key}` ? <Icons.check /> : <Icons.copy />}
                  </IconAction>
                </footer>
              </article>
            ))}
            {pending && (
              <article className="md-ans pending">
                <h3 className="md-q">{pending}</h3>
                <p className="md-ans-wait"><span className="md-ans-dot" aria-hidden="true" />Reading the transcript…</p>
              </article>
            )}
            {error && (
              <div className="md-ans">
                <p className="md-ask-err" role="alert">
                  <span>{error}</span>
                  {last.current && (
                    <button
                      type="button"
                      className="md-link"
                      onClick={() => {
                        const req = last.current;
                        if (!req || pending !== null) return;
                        input.current?.focus();
                        void ask(req);
                      }}
                    >
                      Try again
                    </button>
                  )}
                </p>
              </div>
            )}
          </div>
        </div>
      )}

      {!active && (
        <div className="md-ask-chips" role="group" aria-label="Quick asks">
          {ASK_RECIPES.map((r) => (
            <button
              key={r.id}
              type="button"
              className="md-ask-chip"
              onClick={() => { input.current?.focus(); void ask({ params: { recipe: r.id }, label: r.title }); }}
            >
              {r.title}
            </button>
          ))}
        </div>
      )}

      {empty && <p className="field-err md-ask-hint" id={hintId}>{active ? "Type a question first." : "Type a question, or pick one above."}</p>}

      <form
        className="md-compose"
        onSubmit={(e) => {
          e.preventDefault();
          if (pending !== null) return;
          const text = q.trim();
          if (!text) { setEmpty(true); input.current?.focus(); return; }
          setQ("");
          void ask({ params: { question: text }, label: text });
        }}
      >
        <input
          ref={input}
          value={q}
          name="question"
          onChange={(e) => { setQ(e.target.value); if (empty) setEmpty(false); }}
          onKeyDown={(e) => {
            if (e.key !== "Escape") return;
            if (q) { e.preventDefault(); e.stopPropagation(); setQ(""); setEmpty(false); }
            else if (active && open) { e.preventDefault(); e.stopPropagation(); setOpen(false); }
          }}
          placeholder="Ask about this meeting…"
          aria-label="Ask about this meeting"
          aria-invalid={empty || undefined}
          aria-describedby={empty ? hintId : undefined}
          autoComplete="off"
        />
        <button className="md-send" type="submit" disabled={pending !== null} aria-label="Ask">
          <Icons.arrowUp />
        </button>
      </form>
    </section>
  );
}

function highlight(text: string, q: string): ReactNode[] {
  const out: ReactNode[] = [];
  const lower = text.toLowerCase();
  let at = 0;
  for (let i = lower.indexOf(q); i >= 0; i = lower.indexOf(q, at)) {
    out.push(text.slice(at, i), <mark key={i}>{text.slice(i, i + q.length)}</mark>);
    at = i + q.length;
  }
  out.push(text.slice(at));
  return out;
}
