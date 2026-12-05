import { Fragment, useCallback, useEffect, useId, useMemo, useRef, useState, type ReactNode } from "react";
import { Tabs } from "@base-ui/react/tabs";
import { Menu } from "@base-ui/react/menu";
import {
  call,
  onPush,
  type AskAnswer,
  type AskRecipe,
  type CompanySummary,
  type FeedItem,
  type FolderSummary,
  type MeetingDetail,
  type MeetingTemplateDTO,
  type ProjectTemplateSummary,
  type TagSummary,
} from "../bridge";
import { AIActivityBanner, AIStatusPill, useAIStatus } from "../components/AIStatusPill";
import { AskTemplatesManager } from "../components/AskTemplatesManager";
import { Icons } from "../components/Icons";
import { MicPicker, Notes } from "../components/MeetingPanel";
import { BrandMark } from "../components/AppLogo";
import { autoStopLeft, liveElapsed, useOptionalMeetings } from "../meetings";
import { PersonFace } from "../components/PersonFace";
import { MenuSpecItems } from "../components/ContextMenu";
import { CompanyMark, ItemMenu, MeetingOrganizePopover, type Scope } from "../components/Organize";
import {
  enqueueAutoTag,
  enqueueTagEdit,
  getItemTags,
  meetingDestination,
  meetingTagTip,
  mergeTagLists,
  subscribeItemTags,
  suggestMeetingTags,
  type AutoTagFeedback,
} from "../organization";
import "./meeting-detail.css";
import { fileManagerName, isWindowsPlatform } from "../platform";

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

export interface Turn { speaker: string; speakerKey?: string | null; time: string | null; text: string }

/** Parses "**Speaker** (m:ss) <!-- … -->\nwords" blocks. Imported transcripts
 *  that don't follow it come back as one unlabeled turn per paragraph. */
export function parseTranscript(md: string): Turn[] {
  const turns: Turn[] = [];
  const head = /^\*\*(.+?)\*\*\s*(?:\((\d+:\d{2}(?::\d{2})?)\))?\s*(?:<!--\s*(?:speaker:([^\s>]+))?.*?-->)?\s*$/;
  let cur: Turn | null = null;
  for (const raw of md.split("\n")) {
    const line = raw.trimEnd();
    const m = head.exec(line.trim());
    if (m) {
      if (cur) turns.push(cur);
      cur = { speaker: m[1]!, speakerKey: m[3] ?? null, time: m[2] ?? null, text: "" };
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
    <button type="button" className={"md-ia" + (danger ? " danger" : "")} aria-label={label} data-tip={label} onClick={onClick}>{children}</button>
  );
}


// ── page ─────────────────────────────────────────────────────────────────

export function MeetingDetailScreen({
  id,
  item,
  folders,
  projectTemplates = [],
  companies = [],
  allTags = [],
  selfEmails,
  initialTab,
  initialQuery,
  backLabel,
  onBack,
  onOpenPerson,
  onOpenScope,
  onAutoTagged,
  onNewFolder,
  onEditTags,
  onDelete,
  onOpenSettings,
  onOpenAISettings,
}: {
  id: string;
  /** The feed row, for the folder/tag menu. */
  item: FeedItem | undefined;
  folders: FolderSummary[];
  projectTemplates?: ProjectTemplateSummary[];
  /** Companies in the sidebar: each is an automatic folder of its meetings. */
  companies?: CompanySummary[];
  allTags?: TagSummary[];
  selfEmails?: Set<string>;
  initialTab?: Tab;
  initialQuery?: string;
  /** Open a company, folder or tag (leaves the meeting page). */
  onOpenScope?: (s: Scope) => void;
  /** Tags or folder changed: reload the snapshot. */
  onAutoTagged?: () => void;
  backLabel: string;
  onBack: () => void;
  onOpenPerson: (key: string) => void;
  onNewFolder: (it: FeedItem) => void;
  onEditTags: (it: FeedItem) => void;
  onDelete: (it: FeedItem) => void;
  /** Settings › Meetings. */
  onOpenSettings?: () => void;
  /** Settings › AI & Processing. */
  onOpenAISettings?: () => void;
}) {
  const [m, setM] = useState<MeetingDetail | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [tab, setTab] = useState<Tab>(initialTab ?? "notes");
  const [query, setQuery] = useState(initialQuery ?? "");
  const [ruleOfferState, setRuleOfferState] = useState<{
    companyId: string;
    companyName: string;
    folderId: string;
    folderName: string;
    phase: "ask" | "added";
  } | null>(null);
  const ruleOfferTimer = useRef<number | null>(null);
  const [details, setDetails] = useState(false);
  // A moment to show in the transcript (from an action item, bookmark or answer).
  const [jumpTo, setJumpTo] = useState<number | null>(null);
  const [flash, setFlash] = useState<number | null>(null);
  const [copied, setCopied] = useState<string | null>(null);
  const [notesBusy, setNotesBusy] = useState(false);
  const [editingTitle, setEditingTitle] = useState(false);
  const [titleDraft, setTitleDraft] = useState("");
  const [editingNotes, setEditingNotes] = useState(false);
  const [userNotesDraft, setUserNotesDraft] = useState("");
  const [postNotesDraft, setPostNotesDraft] = useState("");
  const [busyAction, setBusyAction] = useState(false);
  const [templates, setTemplates] = useState<MeetingTemplateDTO[]>([]);
  const [regenTemplateId, setRegenTemplateId] = useState<string>("");
  const [regenerating, setRegenerating] = useState(false);
  const [renamingSpeaker, setRenamingSpeaker] = useState<{ key: string; label: string } | null>(null);
  const [speakerDraft, setSpeakerDraft] = useState("");
  const detailSeq = useRef(0);
  // The document scrolls on its own; the chat dock below it stays put.
  const scroller = useRef<HTMLDivElement>(null);
  const flashTimer = useRef<number | null>(null);
  const detailsId = useId();
  const [autoTagFeedback, setAutoTagFeedback] = useState<AutoTagFeedback | null>(null);
  const [autoTagging, setAutoTagging] = useState(false);
  const [orgError, setOrgError] = useState<string | null>(null);
  const [askRecipes, setAskRecipes] = useState<AskRecipe[]>(ASK_RECIPES);
  const { status: aiStatus } = useAIStatus();
  const meetings = useOptionalMeetings();
  const live = meetings?.data?.live ?? null;
  const isLiveRecording = Boolean(live && (live.phase === "recording" || live.phase === "starting") && live.meetingId === id);
  const isLiveProcessing = Boolean(live?.phase === "processing" && (!live.meetingId || live.meetingId === id));
  const [liveMarked, setLiveMarked] = useState(false);
  useEffect(() => {
    if (!liveMarked) return;
    const t = setTimeout(() => setLiveMarked(false), 1600);
    return () => clearTimeout(t);
  }, [liveMarked]);

  const loadRecipes = useCallback(() => {
    call("meetings.recipes")
      .then((list) => {
        if (Array.isArray(list) && list.length > 0) setAskRecipes(list);
      })
      .catch(() => undefined);
  }, []);

  useEffect(() => {
    call("templates.list").then(setTemplates).catch(() => undefined);
    loadRecipes();
  }, [loadRecipes]);

  const load = useCallback(() => {
    const n = ++detailSeq.current;
    const reqId = id;
    return call("meetings.detail", { id: reqId })
      .then((d) => {
        if (n !== detailSeq.current || d.id !== reqId) return;
        setM(d);
        setRegenTemplateId((prev) => prev || d.templateId || "");
        setError(null);
      })
      .catch((e) => {
        if (n === detailSeq.current) setError(errorText(e));
      });
  }, [id]);

  useEffect(() => {
    if (flashTimer.current != null) { clearTimeout(flashTimer.current); flashTimer.current = null; }
    if (ruleOfferTimer.current != null) { clearTimeout(ruleOfferTimer.current); ruleOfferTimer.current = null; }
    setM(null); setError(null); setTab(initialTab ?? "notes"); setQuery(initialQuery ?? ""); setDetails(false); setFlash(null);
    setEditingTitle(false); setEditingNotes(false); setRenamingSpeaker(null); setRegenTemplateId("");
    setRuleOfferState(null);
    if (scroller.current) scroller.current.scrollTop = 0;
    void load();
    const unsub = onPush((e) => {
      if (e.name === "feed.changed" || e.name === "appleNotes.changed" || e.name === "meeting.changed") {
        void load();
      }
      if (e.name === "meeting.changed") {
        loadRecipes();
      }
    });
    return () => {
      detailSeq.current += 1;
      if (flashTimer.current != null) { clearTimeout(flashTimer.current); flashTimer.current = null; }
      if (ruleOfferTimer.current != null) { clearTimeout(ruleOfferTimer.current); ruleOfferTimer.current = null; }
      unsub();
    };
  }, [load, loadRecipes, initialTab, initialQuery]);

  useEffect(() => {
    if (!copied) return;
    const t = setTimeout(() => setCopied(null), 1400);
    return () => clearTimeout(t);
  }, [copied]);

  const [localTags, setLocalTags] = useState<string[]>(() => (item ? getItemTags(item.id, item.tags ?? []) : []));
  const feedbackSeq = useRef(0);

  useEffect(() => {
    if (!item) { setLocalTags([]); return; }
    return subscribeItemTags(item.id, setLocalTags);
  }, [item?.id]);

  useEffect(() => {
    if (!item) { setLocalTags([]); return; }
    setLocalTags(getItemTags(item.id, item.tags ?? []));
  }, [item?.id, item?.tags]);

  useEffect(() => {
    if (!autoTagFeedback) return;
    const t = setTimeout(() => setAutoTagFeedback(null), 2400);
    return () => clearTimeout(t);
  }, [autoTagFeedback]);
  useEffect(() => { setAutoTagFeedback(null); setOrgError(null); }, [id]);

  const reloadOrg = () => onAutoTagged?.();
  // Swift reads the stored notes (not just the feed snippet) and returns every tag.
  const autoTag = async () => {
    if (!item || autoTagging) return;
    setAutoTagging(true);
    setOrgError(null);
    try {
      const res = await enqueueAutoTag(item.id, item.tags ?? [], () => call("org.autoTag", { itemId: item.id }));
      const seq = ++feedbackSeq.current;
      if (!res.ok) { setAutoTagFeedback({ kind: "error", seq }); return; }
      setAutoTagFeedback(res.added.length ? { kind: "added", tags: res.added, seq } : { kind: "none", seq });
      reloadOrg();
    } finally {
      setAutoTagging(false);
    }
  };
  const editItemTags = async (transform: (current: string[]) => string[]) => {
    if (!item) return;
    setOrgError(null);
    const res = await enqueueTagEdit(item.id, item.tags ?? [], transform, (next) => call("org.setTags", { itemId: item.id, tags: next }));
    if (res.ok) {
      if (res.changed) reloadOrg();
    } else {
      setOrgError(errorText(res.error));
    }
  };

  // A meeting with nothing written up yet opens on what was said (unless explicitly opened to Notes or still recording/processing).
  const hasNotes = !!m && !!(m.summary || m.enhancedNotes || m.userNotes || m.postMeetingNotes || m.actionItems.length || m.bookmarks.length);
  useEffect(() => {
    if (!initialTab && m && !hasNotes && !m.isEnhancingNotes && !isLiveProcessing && !isLiveRecording && m.transcript) {
      setTab("transcript");
    }
  }, [initialTab, m, hasNotes, isLiveProcessing, isLiveRecording]);

  const turns = useMemo(() => (m?.transcript ? parseTranscript(m.transcript) : []), [m?.transcript]);
  const q = query.trim().toLowerCase();
  const shownTurns = q ? turns.filter((t) => t.text.toLowerCase().includes(q) || t.speaker.toLowerCase().includes(q)) : turns;
  const speakers = useMemo(() => [...new Set(turns.map((t) => t.speaker).filter(Boolean))], [turns]);
  const speakerChips = useMemo(() => {
    const seen = new Map<string, string>();
    const aliases = m?.speakerAliases ?? {};
    for (const t of turns) {
      if (!t.speaker) continue;
      let key = t.speakerKey ?? "";
      if (!key) {
        const entry = Object.entries(aliases).find(([, val]) => val === t.speaker);
        key = entry?.[0] ?? `named:${t.speaker.toLowerCase()}`;
      }
      if (!seen.has(key)) seen.set(key, t.speaker);
    }
    return [...seen.entries()].map(([key, label]) => ({ key, label }));
  }, [turns, m?.speakerAliases]);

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

  useEffect(() => {
    const onRenameSpeaker = (ev: Event) => {
      const detail = (ev as CustomEvent<{ key: string; label?: string }>).detail;
      if (!detail?.key) return;
      setTab("transcript");
      setRenamingSpeaker({ key: detail.key, label: detail.label ?? "" });
      setSpeakerDraft(detail.label ?? "");
    };
    window.addEventListener("resonant:rename-speaker", onRenameSpeaker);
    return () => window.removeEventListener("resonant:rename-speaker", onRenameSpeaker);
  }, []);

  const showAt = (sec: number) => { setTab("transcript"); setQuery(""); setJumpTo(sec); };

  const copy = async (what: string, text: string) => {
    const res = await call("clipboard.write", { text }).catch(() => null);
    if (res?.ok) setCopied(what);
  };

  const run = (p: Promise<unknown>) => p.catch((e) => setError(errorText(e)));

  const saveTitle = async () => {
    if (!m || busyAction) { setEditingTitle(false); return; }
    const next = titleDraft.trim();
    if (!next || next === m.title) { setEditingTitle(false); return; }
    setBusyAction(true);
    setError(null);
    try {
      const updated = await call("meetings.update", { id: m.id, customTitle: next });
      setM(updated);
      setEditingTitle(false);
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusyAction(false);
    }
  };

  const saveNotes = async () => {
    if (!m || busyAction) return;
    setBusyAction(true);
    setError(null);
    try {
      const updated = await call("meetings.update", {
        id: m.id,
        userNotes: userNotesDraft,
        postMeetingNotes: postNotesDraft,
      });
      setM(updated);
      setEditingNotes(false);
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusyAction(false);
    }
  };

  const toggleActionItem = async (a: MeetingDetail["actionItems"][number]) => {
    if (!m || busyAction) return;
    setBusyAction(true);
    setError(null);
    try {
      const updated = await call("meetings.toggleActionItem", {
        id: m.id,
        actionItemId: a.id,
        text: a.text,
        owner: a.owner,
        due: a.due,
        done: !a.done,
        seconds: a.seconds,
      });
      setM(updated);
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusyAction(false);
    }
  };

  const regenerateNotes = async () => {
    if (!m || regenerating) return;
    setRegenerating(true);
    setError(null);
    try {
      const updated = await call("meetings.regenerateNotes", {
        id: m.id,
        templateId: regenTemplateId || null,
      });
      setM(updated);
    } catch (e) {
      setError(errorText(e));
    } finally {
      setRegenerating(false);
    }
  };

  const submitSpeakerRename = async () => {
    if (!m || !renamingSpeaker || busyAction) return;
    setBusyAction(true);
    setError(null);
    try {
      const updated = await call("meetings.renameSpeaker", {
        id: m.id,
        speakerKey: renamingSpeaker.key,
        label: speakerDraft.trim(),
      });
      setM(updated);
      setRenamingSpeaker(null);
      setSpeakerDraft("");
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusyAction(false);
    }
  };

  const handleAppleNotes = async () => {
    if (!m || notesBusy) return;
    setNotesBusy(true);
    setError(null);
    try {
      if (m.appleNotesSynced) {
        await call("appleNotes.openNote", { id });
      } else {
        const res = await call("appleNotes.syncMeeting", { id });
        if (!res.ok) {
          setError(res.error ?? "Could not back up this meeting to Apple Notes.");
          return;
        }
        setM((prev) => (prev ? { ...prev, appleNotesSynced: true } : prev));
        setCopied("appleNotes");
      }
    } catch (e) {
      setError(errorText(e));
    } finally {
      setNotesBusy(false);
    }
  };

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
  // Where the meeting lives and which topics its notes point to.
  const dest = meetingDestination(item, folders, companies);
  const itemTags = localTags;
  const suggestedTags = m && item ? suggestMeetingTags(m.title, notesText, itemTags) : [];

  const isRecordingThis = Boolean(meetings?.recording && meetings.data?.live?.meetingId === id);
  const canContinueHere = !isWindowsPlatform()
    && Boolean(m?.canContinue ?? true)
    && !meetings?.recording
    && meetings?.data?.live?.phase !== "processing";
  const handleContinue = async () => {
    if (busyAction || meetings?.busy) return;
    setBusyAction(true);
    setError(null);
    try {
      if (meetings) {
        const err = await meetings.continueMeeting(id);
        if (err) setError(err);
      } else {
        await call("meetings.continue", { meetingId: id });
      }
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusyAction(false);
    }
  };

  return (
    <section className="md-shell" aria-busy={!m}>
      <div className="md-scroll" ref={scroller}>
        <div className="col md-page">
          <div className="md-top">
            <button className="scr-back" type="button" onClick={onBack}><Icons.back />{backLabel}</button>
            {m && (
              <span className="md-acts">
                {isRecordingThis && (
                  <span className="md-rec-pill" role="status"><span className="mc-rec" aria-hidden="true" />Recording</span>
                )}
                {!isRecordingThis && canContinueHere && (
                  <button
                    type="button"
                    className="btn s sm md-continue"
                    disabled={busyAction || Boolean(meetings?.busy)}
                    onClick={() => void handleContinue()}
                  >
                    <span className="mp-dot" aria-hidden="true" />
                    Continue
                  </button>
                )}
                {m.hasAudio && <IconAction label="Play audio" onClick={() => run(call("meetings.openAudio", { id }))}><Icons.play /></IconAction>}
                {!isWindowsPlatform() && (
                  <IconAction
                    label={copied === "appleNotes" ? "Backed up to Apple Notes" : m.appleNotesSynced ? "Open in Apple Notes" : "Back up to Apple Notes"}
                    onClick={() => void handleAppleNotes()}
                  >
                    {copied === "appleNotes" ? <Icons.check /> : <Icons.note />}
                  </IconAction>
                )}
                {m.transcript && <IconAction label={`Show in ${fileManagerName()}`} onClick={() => run(call("meetings.revealFile", { id }))}><Icons.folder /></IconAction>}
                {item && <IconAction label="Delete meeting" danger onClick={() => onDelete(item)}><Icons.trash /></IconAction>}
                {item && <ItemMenu item={item} folders={folders} onNewFolder={() => onNewFolder(item)} onEditTags={() => onEditTags(item)} onAutoTag={() => void autoTag()} />}
                {onOpenSettings && <><span className="md-acts-sep" aria-hidden="true" /><IconAction label="Meeting settings" onClick={onOpenSettings}><Icons.gear /></IconAction></>}
              </span>
            )}
          </div>

          <header className="md-head">
            <h1 className="md-title">
              {editingTitle ? (
                <input
                  className="md-title-edit"
                  autoFocus
                  value={titleDraft}
                  onChange={(e) => setTitleDraft(e.target.value)}
                  onBlur={() => void saveTitle()}
                  onKeyDown={(e) => {
                    if (e.key === "Enter") { e.preventDefault(); void saveTitle(); }
                    if (e.key === "Escape") { e.preventDefault(); setEditingTitle(false); }
                  }}
                  aria-label="Meeting title"
                />
              ) : (
                <button
                  type="button"
                  className="md-title-btn"
                  title="Click to rename meeting"
                  onClick={() => {
                    if (!m) return;
                    setTitleDraft(m.title);
                    setEditingTitle(true);
                  }}
                >
                  {m?.title ?? item?.title ?? "Meeting"}
                </button>
              )}
            </h1>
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
            {people.length > 0 && m && (() => {
              const nonSelf = people.filter((p) => !p.email || !selfEmails?.has(p.email.toLowerCase()));
              const hasSelf = people.some((p) => !!p.email && selfEmails?.has(p.email.toLowerCase()));
              return (
                <ul className="md-people" aria-label="People">
                  {nonSelf.map((p, i) => {
                    const key = (p.email?.toLowerCase() ?? p.name?.toLowerCase()) || "";
                    const organizer = !!m.organizer && (p.name === m.organizer || (!!p.email && p.email.split("@")[0] === m.organizer));
                    const pFirst = (p.name ?? "").trim().split(/\s+/)[0]?.toLowerCase() ?? "";
                    const matchedChip = speakerChips.find((sp) => {
                      const sl = sp.label.toLowerCase();
                      return (p.name && sl === p.name.toLowerCase()) || (pFirst.length >= 2 && sl.startsWith(pFirst));
                    });
                    return (
                      <li key={i}>
                        <button
                          type="button"
                          className="md-pill"
                          data-ctx="person"
                          data-ctx-id={key}
                          data-speaker-key={matchedChip?.key ?? ""}
                          onClick={() => key && onOpenPerson(key)}
                          title={p.email ?? undefined}
                        >
                          <PersonFace className="face md-face" name={p.name} email={p.email} letters={2} />
                          <span className="md-pill-n">{p.name ?? p.email?.split("@")[0]}</span>
                          {p.email && p.name && <span className="sr-only">, {p.email}</span>}
                          {organizer && <span className="md-pill-tag">Organizer</span>}
                        </button>
                      </li>
                    );
                  })}
                  {hasSelf && (
                    <li key="self">
                      <span className="md-pill me" tabIndex={0} data-ctx="self-pill">
                        <PersonFace className="face md-face" name="You" email={null} letters={1} />
                        <span className="md-pill-n">You</span>
                      </span>
                    </li>
                  )}
                </ul>
              );
            })()}

            {m && (() => {
              const currentFolderId = m.folderId ?? item?.folderIds?.[0] ?? null;
              const currentFolder = currentFolderId ? folders.find((f) => f.id === currentFolderId) : undefined;
              const topSugg = !currentFolderId ? item?.suggestions?.[0] : undefined;
              const meetingCompanies = (item?.companyIds ?? [])
                .map((cid) => companies.find((c) => (c.id || `co_dom_${c.domain}`) === cid))
                .filter((c): c is CompanySummary => !!c);
              const singleEligibleCompany = meetingCompanies.length === 1 && meetingCompanies[0]!.count >= 2 ? meetingCompanies[0]! : undefined;

              const fileInto = async (folderId: string | null, folderName?: string) => {
                if (!m) return;
                if (folderId) {
                  await call("org.addToFolder", { itemId: m.id, folderId });
                } else if (m.folderId) {
                  await call("org.removeFromFolder", { itemId: m.id, folderId: m.folderId });
                }
                await load();
                if (folderId && folderName && singleEligibleCompany) {
                  const cid = singleEligibleCompany.id || `co_dom_${singleEligibleCompany.domain}`;
                  if (singleEligibleCompany.ruleOffer) {
                    setRuleOfferState({
                      companyId: cid,
                      companyName: singleEligibleCompany.name,
                      folderId,
                      folderName,
                      phase: "ask",
                    });
                  }
                }
              };

              const acceptSuggested = async () => {
                if (!m || !topSugg) return;
                if (topSugg.folderID) {
                  await fileInto(topSugg.folderID, topSugg.name);
                } else {
                  const created = await call("org.createFolder", { name: topSugg.name, itemId: m.id });
                  await load();
                  if (created.folderId && singleEligibleCompany?.ruleOffer) {
                    const cid = singleEligibleCompany.id || `co_dom_${singleEligibleCompany.domain}`;
                    setRuleOfferState({
                      companyId: cid,
                      companyName: singleEligibleCompany.name,
                      folderId: created.folderId,
                      folderName: topSugg.name,
                      phase: "ask",
                    });
                  }
                }
              };

              const availableTemplates = projectTemplates.filter(
                (t) =>
                  !folders.some(
                    (f) =>
                      f.origin === `template:${t.id}` ||
                      f.id === t.id ||
                      f.name.trim().toLowerCase() === t.name.trim().toLowerCase()
                  )
              );
              const projectPickerEntries = [
                ...(folders.length > 0
                  ? [
                      {
                        type: "radio" as const,
                        value: currentFolderId ?? "",
                        onValueChange: (v: string) => {
                          const target = folders.find((f) => f.id === v);
                          void fileInto(v || null, target?.name);
                        },
                        options: folders.map((f) => ({ value: f.id, label: f.name })),
                      },
                      { type: "separator" as const },
                    ]
                  : []),
                ...(availableTemplates.length > 0
                  ? [
                      { type: "label" as const, label: "Templates" },
                      ...availableTemplates.map((t) => ({
                        type: "item" as const,
                        label: t.name,
                        icon: <Icons.plus />,
                        onSelect: () => {
                          void call("org.createFolder", {
                            name: t.name,
                            templateId: t.id,
                            origin: "template",
                            itemId: m.id,
                          }).then(() => load());
                        },
                      })),
                    ]
                  : []),
                ...(item
                  ? [
                      {
                        type: "item" as const,
                        label: "New Project…",
                        icon: <Icons.plus />,
                        onSelect: () => onNewFolder(item),
                      },
                    ]
                  : []),
                ...(currentFolderId
                  ? [
                      { type: "separator" as const },
                      {
                        type: "item" as const,
                        label: "Remove from Project",
                        onSelect: () => { void fileInto(null); },
                      },
                    ]
                  : []),
              ];

              if (ruleOfferState) {
                return (
                  <div className="md-filing" role="status">
                    <Icons.folder />
                    {ruleOfferState.phase === "ask" ? (
                      <>
                        <span>
                          Filed to <b>{ruleOfferState.folderName}</b>. Always file <b>{ruleOfferState.companyName}</b> here?
                        </span>
                        <button
                          type="button"
                          className="btn s sm"
                          onClick={async () => {
                            await call("org.setEntityRule", {
                              kind: "company",
                              value: ruleOfferState.companyId,
                              folderId: ruleOfferState.folderId,
                            });
                            setRuleOfferState({ ...ruleOfferState, phase: "added" });
                            ruleOfferTimer.current = window.setTimeout(() => setRuleOfferState(null), 6000);
                          }}
                        >
                          Always
                        </button>
                        <button
                          type="button"
                          className="btn g sm"
                          onClick={async () => {
                            await call("org.dismissRuleOffer", { companyId: ruleOfferState.companyId });
                            setRuleOfferState(null);
                          }}
                        >
                          Not now
                        </button>
                      </>
                    ) : (
                      <>
                        <span>
                          Filed to <b>{ruleOfferState.folderName}</b> · {ruleOfferState.companyName} → {ruleOfferState.folderName} rule added
                        </span>
                        <button
                          type="button"
                          className="md-link"
                          onClick={async () => {
                            await call("org.setEntityRule", {
                              kind: "company",
                              value: ruleOfferState.companyId,
                              folderId: null,
                            });
                            setRuleOfferState(null);
                          }}
                        >
                          Undo
                        </button>
                      </>
                    )}
                  </div>
                );
              }

              if (currentFolder && m.filedReason) {
                return (
                  <div className="md-filing">
                    <Menu.Root>
                      <Menu.Trigger className="proj-chip">
                        <Icons.folder />
                        <span>{currentFolder.name}</span>
                        <Icons.chevDown />
                      </Menu.Trigger>
                      <Menu.Portal>
                        <Menu.Positioner side="bottom" align="start" sideOffset={4} collisionPadding={8}>
                          <Menu.Popup className="menu">
                            <MenuSpecItems entries={projectPickerEntries} />
                          </Menu.Popup>
                        </Menu.Positioner>
                      </Menu.Portal>
                    </Menu.Root>
                    <span className="md-filing-meta">
                      by {m.filedReason} ·{" "}
                      <Menu.Root>
                        <Menu.Trigger className="md-link">Change</Menu.Trigger>
                        <Menu.Portal>
                          <Menu.Positioner side="bottom" align="start" sideOffset={4} collisionPadding={8}>
                            <Menu.Popup className="menu">
                              <MenuSpecItems entries={projectPickerEntries} />
                            </Menu.Popup>
                          </Menu.Positioner>
                        </Menu.Portal>
                      </Menu.Root>
                    </span>
                  </div>
                );
              }

              if (topSugg) {
                return (
                  <div className="md-filing">
                    <Icons.folder />
                    <span>Part of <b>{topSugg.name}</b>?</span>
                    <button type="button" className="btn s sm" onClick={() => void acceptSuggested()}>
                      Yes
                    </button>
                    <Menu.Root>
                      <Menu.Trigger className="btn g sm">Other<Icons.chevDown /></Menu.Trigger>
                      <Menu.Portal>
                        <Menu.Positioner side="bottom" align="start" sideOffset={4} collisionPadding={8}>
                          <Menu.Popup className="menu">
                            <MenuSpecItems entries={projectPickerEntries} />
                          </Menu.Popup>
                        </Menu.Positioner>
                      </Menu.Portal>
                    </Menu.Root>
                    <button
                      type="button"
                      className="md-ia"
                      aria-label="Dismiss filing suggestion"
                      onClick={() => void call("org.dismissFilingSuggestion", { meetingId: m.id })}
                    >
                      <Icons.x />
                    </button>
                    <span className="md-filing-reason">{topSugg.reason}</span>
                  </div>
                );
              }

              return null;
            })()}

            {m && item && (
              <div className="md-org" role="group" aria-label="Folders and tags">
                {dest.companies.map((c) => {
                  const cid = c.id || c.domain;
                  return (
                    <button key={cid} type="button" className="md-chip" data-tip={`Automatic folder · Open ${c.name}`}
                      onClick={() => onOpenScope?.({ type: "company", domain: cid })}>
                      <CompanyMark className="md-co" domain={c.domain} name={c.name} size={16} />
                      <span className="md-chip-n">{c.name}</span>
                    </button>
                  );
                })}
                {dest.folder && (
                  <button type="button" className="md-chip" data-tip={`Folder · Open ${dest.folder.name}`}
                    onClick={() => onOpenScope?.({ type: "folder", id: dest.folder!.id })}>
                    <Icons.folder /><span className="md-chip-n">{dest.folder.name}</span>
                  </button>
                )}
                {itemTags.map((t) => (
                  <span key={t} className="md-chip md-tag">
                    <button type="button" className="md-tag-open" data-tip={`Open #${t}`} onClick={() => onOpenScope?.({ type: "tag", name: t })}>#{t}</button>
                    <button type="button" className="md-tag-x" aria-label={`Remove tag ${t}`} onClick={() => void editItemTags((cur) => cur.filter((x) => x.toLowerCase() !== t.toLowerCase()))}><Icons.x /></button>
                  </span>
                ))}
                {suggestedTags.map((t) => (
                  <button key={t} type="button" className="md-chip ghost" aria-label={`Add suggested tag ${t}`} data-tip="Suggested from the notes · Click to add"
                    onClick={() => void editItemTags((cur) => mergeTagLists(cur, [t]))}>
                    <Icons.plus />#{t}
                  </button>
                ))}
                <MeetingOrganizePopover
                  item={item}
                  folders={folders}
                  companies={companies}
                  allTags={allTags}
                  notesText={notesText}
                  onOpenScope={(s) => onOpenScope?.(s)}
                  onNewFolder={onNewFolder}
                  onChanged={reloadOrg}
                  trigger={{
                    className: "md-chip md-org-btn",
                    label: "Tags and folders",
                    tip: meetingTagTip(dest, autoTagFeedback),
                    tipSeq: autoTagFeedback?.seq,
                    busy: autoTagging,
                    onContextMenu: (e) => { e.preventDefault(); e.stopPropagation(); void autoTag(); },
                    children: <>{autoTagFeedback?.kind === "added" && autoTagFeedback.tags.length ? <Icons.check /> : <Icons.tag />}<span className="md-chip-n">Tags and folders</span></>,
                  }}
                />
              </div>
            )}
            {orgError && <p className="md-err" role="alert">{orgError}</p>}

            {error && m && <p className="md-err" role="alert">{error}</p>}
          </header>

          {isLiveRecording && live && meetings && (() => {
            const stopIn = autoStopLeft(live, meetings.now);
            return (
              <section className="md-live" aria-label="Live meeting recording">
                <div className="md-live-top">
                  <span className={"mc-rec" + (live.paused ? " paused" : "")} aria-hidden="true" />
                  <span className="md-live-status">{live.paused ? "Paused" : "Recording"}</span>
                  <span className="md-live-time">{liveElapsed(live, meetings.now)}</span>
                  <MicPicker />
                  <div className="md-live-acts">
                    <button type="button" className="btn s sm" onClick={() => void meetings.togglePause()} disabled={meetings.busy}>
                      {live.paused ? <><Icons.play />Resume</> : <><Icons.pause />Pause</>}
                    </button>
                    <button
                      type="button"
                      className="btn s sm"
                      onClick={async () => setLiveMarked(await meetings.bookmark())}
                      disabled={Boolean(live.paused)}
                      aria-label="Bookmark this moment"
                    >
                      {liveMarked ? <><Icons.check />Marked</> : <><Icons.bookmark />Bookmark</>}
                    </button>
                    <button type="button" className="btn p sm" onClick={() => void meetings.stop()} disabled={meetings.busy}>
                      <span className="mp-sq" aria-hidden="true" />Stop
                    </button>
                  </div>
                </div>
                {stopIn != null && (
                  <div className="mp-alert mp-autostop" role="status">
                    <span>The call ended. Recording stops in <b className="mp-count">{stopIn}s</b>.</span>
                    <button type="button" className="btn s sm" onClick={() => void meetings.keepRecording()} disabled={meetings.busy}>Keep recording</button>
                  </div>
                )}
                {(live.audioHealth || live.error) && <p className="mp-alert">{live.error ?? live.audioHealth}</p>}
                <Notes key={live.startedAt ?? "idle"} initial={live.notes ?? ""} disabled={false} session={live.startedAt ?? null} />
              </section>
            );
          })()}

          {m && (
            <Tabs.Root className="md-tabs" value={tab} onValueChange={(v) => setTab(v as Tab)}>
              <div className="md-tabbar">
                <Tabs.List className="tabs">
                  <Tabs.Tab className="tab" value="notes">Notes</Tabs.Tab>
                  <Tabs.Tab className="tab" value="transcript">Transcript{turns.length ? <span className="tab-c">{turns.length}</span> : null}</Tabs.Tab>
                  <Tabs.Indicator className="tab-ind" />
                </Tabs.List>
                {tab === "notes" && (
                  <span className="md-tools">
                    {m.transcript && templates.length > 0 && (
                      <>
                        <span className="set-select-wrap">
                          <select
                            className="set-select"
                            aria-label="Note template"
                            value={regenTemplateId}
                            onChange={(e) => setRegenTemplateId(e.target.value)}
                            disabled={regenerating}
                          >
                            <option value="">Default template</option>
                            {templates.map((tpl) => (
                              <option key={tpl.id} value={tpl.id}>{tpl.name}</option>
                            ))}
                          </select>
                          <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                        </span>
                        <button
                          className="btn s sm"
                          type="button"
                          disabled={regenerating}
                          onClick={() => void regenerateNotes()}
                        >
                          {regenerating ? "Regenerating…" : "Regenerate notes"}
                        </button>
                      </>
                    )}
                    {notesText && (
                      <button className="btn g sm" type="button" onClick={() => copy("notes", notesText)}>
                        {copied === "notes" ? <><Icons.check />Copied</> : <><Icons.copy />Copy</>}
                      </button>
                    )}
                  </span>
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
                {(() => {
                  const enhancing = Boolean(isLiveProcessing || m.isEnhancingNotes || regenerating);
                  const noteEngineLabel = m.enhancedNotesEngine ?? aiStatus?.resolvedMeetings?.label ?? null;
                  const noteEngineLower = (m.enhancedNotesEngine ?? "").toLowerCase();
                  const isFallbackNotes = !enhancing && Boolean(
                    m.enhancedNotes && (
                      noteEngineLower.includes("apple intelligence")
                      || noteEngineLower.includes("built-in")
                      || noteEngineLower.includes("local engine")
                      || noteEngineLower === "on-device"
                    )
                  );
                  return (
                    <>
                      <AIActivityBanner
                        active={enhancing}
                        title={isLiveProcessing
                          ? (live?.status ?? "Finishing transcript & meeting notes…")
                          : regenerating
                            ? "Regenerating meeting notes…"
                            : "Enhancing meeting notes…"}
                        engineLabel={isLiveProcessing ? (live?.aiEngineLabel ?? aiStatus?.resolvedMeetings?.label) : aiStatus?.resolvedMeetings?.label}
                        engineId={isLiveProcessing ? (live?.aiEngineId ?? aiStatus?.resolvedMeetings?.engineId) : aiStatus?.resolvedMeetings?.engineId}
                        phases={isLiveProcessing && live?.processing?.length ? live.processing : undefined}
                        fallbackWarning={isFallbackNotes
                          ? `Generated using ${m.enhancedNotesEngine}. Connect Gemini, Claude Code, Codex, or Local AI for richer notes.`
                          : null}
                        onSwitchEngine={onOpenAISettings}
                      />
                      {hasNotes && (
                        <div className="md-note-attr">
                          <span className="md-note-attr-eng">
                            Generated with {noteEngineLabel ?? "Built-in Local Engine"}
                          </span>
                          <AIStatusPill compact task="meetings" onOpenSettings={onOpenAISettings} />
                          {m.transcript && (
                            <button
                              type="button"
                              className="btn g sm"
                              disabled={regenerating}
                              onClick={() => void regenerateNotes()}
                            >
                              {regenerating ? "Regenerating…" : "Regenerate"}
                            </button>
                          )}
                        </div>
                      )}
                      {!hasNotes && !enhancing && !isLiveRecording && (
                        <div className="empty">No notes for this meeting yet.{m.transcript ? " The transcript is under Transcript." : ""}</div>
                      )}
                    </>
                  );
                })()}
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
                        <li key={a.id ?? i} className={a.done ? "done" : ""}>
                          <button
                            type="button"
                            className={"md-box-btn" + (a.done ? " done" : "")}
                            aria-label={a.done ? `Mark "${a.text}" incomplete` : `Mark "${a.text}" complete`}
                            aria-pressed={a.done}
                            disabled={busyAction}
                            onClick={() => void toggleActionItem(a)}
                          >
                            {a.done && <Icons.check />}
                          </button>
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
                <section className="md-sec">
                  <div className="ins-card-head">
                    <h2 className="md-h">Your notes</h2>
                    {!editingNotes && (
                      <button
                        type="button"
                        className="btn g sm"
                        onClick={() => {
                          setUserNotesDraft(m.userNotes ?? "");
                          setPostNotesDraft(m.postMeetingNotes ?? "");
                          setEditingNotes(true);
                        }}
                      >
                        {m.userNotes || m.postMeetingNotes ? "Edit notes" : "Add notes"}
                      </button>
                    )}
                  </div>
                  {editingNotes ? (
                    <div className="tpl-editor">
                      <label className="field">
                        <span className="field-l">Meeting notes</span>
                        <textarea
                          className="md-notes-edit"
                          value={userNotesDraft}
                          onChange={(e) => setUserNotesDraft(e.target.value)}
                          placeholder="Notes captured during the meeting…"
                        />
                      </label>
                      <label className="field">
                        <span className="field-l">Post-meeting notes</span>
                        <textarea
                          className="md-notes-edit"
                          value={postNotesDraft}
                          onChange={(e) => setPostNotesDraft(e.target.value)}
                          placeholder="Follow-up thoughts, decisions, context…"
                        />
                      </label>
                      <div className="md-notes-acts">
                        <button type="button" className="btn p sm" disabled={busyAction} onClick={() => void saveNotes()}>
                          {busyAction ? "Saving…" : "Save notes"}
                        </button>
                        <button type="button" className="btn g sm" disabled={busyAction} onClick={() => setEditingNotes(false)}>
                          Cancel
                        </button>
                      </div>
                    </div>
                  ) : (
                    <>
                      {m.userNotes && <Markdown text={m.userNotes} />}
                      {m.postMeetingNotes && <Markdown text={m.postMeetingNotes} />}
                      {!m.userNotes && !m.postMeetingNotes && (
                        <small className="ins-stat-sub">No personal notes yet.</small>
                      )}
                    </>
                  )}
                </section>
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
                {speakerChips.length > 0 && (
                  <div className="md-spks" aria-label="Speakers (click to rename)">
                    {speakerChips.map((sp) => (
                      renamingSpeaker?.key === sp.key ? (
                        <form
                          key={sp.key}
                          className="md-spk-edit"
                          onSubmit={(e) => { e.preventDefault(); void submitSpeakerRename(); }}
                        >
                          <input
                            className="ai-input narrow"
                            autoFocus
                            value={speakerDraft}
                            onChange={(e) => setSpeakerDraft(e.target.value)}
                            placeholder="Speaker name"
                            aria-label={`Rename ${sp.label}`}
                          />
                          <button type="submit" className="btn p sm" disabled={busyAction}>Save</button>
                          <button type="button" className="btn g sm" onClick={() => setRenamingSpeaker(null)}>Cancel</button>
                        </form>
                      ) : (
                        <button
                          key={sp.key}
                          type="button"
                          className="md-spk-chip"
                          title={`Rename speaker "${sp.label}"`}
                          onClick={() => {
                            setRenamingSpeaker(sp);
                            setSpeakerDraft(sp.label);
                          }}
                        >
                          {sp.label}
                        </button>
                      )
                    ))}
                  </div>
                )}
                {!m.transcript && <div className="empty">No transcript was saved for this meeting.</div>}
                {m.transcript && shownTurns.length === 0 && <div className="empty">Nothing in the transcript matches “{query}”.</div>}
                <ol className="md-turns">
                  {shownTurns.map((t, i) => {
                    const same = !q && i > 0 && shownTurns[i - 1]!.speaker === t.speaker;
                    return (
                      <li
                        key={i}
                        tabIndex={0}
                        data-turn={i}
                        data-ctx="turn"
                        data-ctx-id={`${m.id}:${i}`}
                        data-turn-text={t.text}
                        data-turn-time={t.time ?? ""}
                        data-turn-speaker={t.speaker}
                        className={"md-turn" + (t.speaker === "You" || t.speaker === "Me" ? " me" : "") + (same ? " cont" : "") + (flash === i && !q ? " flash" : "")}
                        data-speaker={speakers.indexOf(t.speaker) % 6}
                      >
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
              recipes={askRecipes}
              onRecipesChange={setAskRecipes}
              resolvedEngineLabel={aiStatus?.resolvedMeetings.label}
              resolvedEngineId={aiStatus?.resolvedMeetings.engineId}
              onOpenAISettings={onOpenAISettings}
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
const ASK_RECIPES: AskRecipe[] = [
  { id: "whatDidIMiss", title: "Quick Recap", isBuiltIn: true },
  { id: "summarizeKeyDecisions", title: "Key Decisions", isBuiltIn: true },
  { id: "extractActionItems", title: "Action Items", isBuiltIn: true },
  { id: "objectionsAndRisks", title: "Risks & Blockers", isBuiltIn: true },
];

type AskRequest = { params: { question?: string; recipe?: string }; label: string };

/** Grounded Q&A over this meeting's transcript and notes, as a chat pinned to
 *  the bottom of the page: answers read oldest to newest above the field, and
 *  every [m:ss] jumps to that turn in the transcript. */
function MeetingAsk({
  id,
  recipes,
  onRecipesChange,
  resolvedEngineLabel,
  resolvedEngineId,
  onOpenAISettings,
  onCite,
  onCopy,
  copied,
}: {
  id: string;
  recipes: AskRecipe[];
  onRecipesChange: (next: AskRecipe[]) => void;
  resolvedEngineLabel?: string | null;
  resolvedEngineId?: string | null;
  onOpenAISettings?: () => void;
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
  const [templatesOpen, setTemplatesOpen] = useState(false);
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

  useEffect(() => {
    const onAskMoment = (ev: Event) => {
      const detail = (ev as CustomEvent<{ meetingId?: string; speaker?: string; time?: string; text?: string }>).detail;
      if (!detail || (detail.meetingId && detail.meetingId !== id)) return;
      const snippet = detail.text ? `"${detail.text.slice(0, 120)}"` : "";
      const who = detail.speaker ? `${detail.speaker}${detail.time ? ` (${detail.time})` : ""}: ` : "";
      setQ(`About ${who}${snippet} — `);
      setOpen(true);
      requestAnimationFrame(() => input.current?.focus());
    };
    const onFocusAsk = () => {
      setOpen(true);
      requestAnimationFrame(() => input.current?.focus());
    };
    window.addEventListener("resonant:ask-moment", onAskMoment);
    window.addEventListener("resonant:focus-ask", onFocusAsk);
    return () => {
      window.removeEventListener("resonant:ask-moment", onAskMoment);
      window.removeEventListener("resonant:focus-ask", onFocusAsk);
    };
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

      {pending && (
        <AIActivityBanner
          active
          title={`Thinking: ${pending}`}
          engineLabel={resolvedEngineLabel}
          engineId={resolvedEngineId}
          onSwitchEngine={onOpenAISettings}
        />
      )}

      <div className="md-ask-head">
        <AIStatusPill compact task="meetings" onOpenSettings={onOpenAISettings} />
        <div className="md-ask-head-tools">
          <button
            type="button"
            className="btn g sm"
            aria-expanded={templatesOpen}
            onClick={() => setTemplatesOpen((v) => !v)}
          >
            {templatesOpen ? "Done editing" : "Templates"}
          </button>
        </div>
      </div>

      {templatesOpen && (
        <AskTemplatesManager
          recipes={recipes}
          onRecipesChange={onRecipesChange}
          onRunRecipe={(r) => {
            setTemplatesOpen(false);
            input.current?.focus();
            void ask({ params: { recipe: r.id }, label: r.title });
          }}
        />
      )}

      {!active && (
        <div className="md-ask-chips" role="group" aria-label="Quick asks">
          {recipes.map((r) => (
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
