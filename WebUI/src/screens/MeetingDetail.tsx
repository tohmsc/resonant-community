import { Fragment, useCallback, useEffect, useId, useMemo, useRef, useState, type ReactNode } from "react";
import { Tabs } from "@base-ui/react/tabs";
import { Menu } from "@base-ui/react/menu";
import {
  call,
  isMeetingNotesConflict,
  onPush,
  type AskAnswer,
  type AskRecipe,
  type CompanySummary,
  type FeedItem,
  type FolderSummary,
  type MeetingDetail,
  type MeetingScreenScene,
  type MeetingTemplateDTO,
  type MeetingUpdateResult,
  type ProjectTemplateSummary,
  type SpeakerVoiceStatus,
  type TagSummary,
} from "../bridge";
import { AIActivityBanner, AIStatusPill, useAIStatus } from "../components/AIStatusPill";
import { AskTemplatesManager } from "../components/AskTemplatesManager";
import { Icons } from "../components/Icons";
import { FolderGlyph } from "../components/FolderEmoji";
import { MicPicker, Notes } from "../components/MeetingPanel";
import { MeetingScreenTimeline, type CorrelatedTranscriptTurn } from "../components/MeetingScreenTimeline";
import { BrandMark } from "../components/AppLogo";
import { autoStopHeadline, autoStopLeft, liveElapsed, useMeetingsNow, useOptionalMeetings } from "../meetings";
import type { LiveMeeting } from "../bridge";
import { PersonFace } from "../components/PersonFace";
import { MenuSpecButton, MenuSpecItems, type MenuEntry } from "../components/ContextMenu";
import { CompanyMark, ItemMenu, MeetingOrganizePopover, type Scope } from "../components/Organize";
import {
  enqueueAutoTag,
  enqueueTagEdit,
  getItemTags,
  meetingDestination,
  meetingTagTip,
  subscribeItemTags,
  type AutoTagFeedback,
} from "../organization";
import "./meeting-detail.css";
import { fileManagerName, isWindowsPlatform } from "../platform";
import { formatActionDue, stripDuplicateActionItemsSection } from "../meetingActionItems";
import {
  clearActiveNotesBase,
  clearSavedDraftRevision,
  computeMeetingDraft,
  getEffectiveExpectedNotesBase,
  getInitialMeetingDraft,
  hasNotesDraftConflict,
  rebaseNotesDraftOnLatest,
  setActiveNotesBase,
  syncMatchedNotesBase,
  updateDraftEntry,
} from "../meetingEditDrafts";

// The meeting page: a compact header (when, how long, on what, merged people &
// organization context), Notes and Transcript as tabs in a scrolling document,
// and a minified floating pill Ask dock centered near the bottom when a
// transcript is present.

type Tab = "notes" | "transcript" | "screens";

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

function NotesDraftConflictBanner({ onMerge }: { onMerge: () => void }) {
  return (
    <div className="scr-err" role="alert">
      <span>Personal notes were updated while you were editing. Merge before saving so nothing is lost.</span>
      <button type="button" className="btn g sm" onClick={onMerge}>
        Merge with latest notes
      </button>
    </div>
  );
}

const NOTES_CONFLICT_ERROR =
  "Personal notes were updated while you were editing. Merge before saving so nothing is lost.";
const NOTES_MATCHED_RETRY_NOTICE =
  "Personal notes were updated elsewhere to match part of your draft. Click Save notes again to save the remaining edits.";

async function continueMeetingCall(
  meetings: ReturnType<typeof useOptionalMeetings>,
  meetingId: string,
): Promise<string | null> {
  if (meetings) return meetings.continueMeeting(meetingId);
  await call("meetings.continue", { meetingId });
  return null;
}

async function commitFolderAssignment(
  meetingId: string,
  prevFolderId: string | null | undefined,
  nextFolderId: string | null,
): Promise<void> {
  if (nextFolderId) {
    await call("org.addToFolder", { itemId: meetingId, folderId: nextFolderId });
  } else if (prevFolderId) {
    await call("org.removeFromFolder", { itemId: meetingId, folderId: prevFolderId });
  }
}

// ── transcript ───────────────────────────────────────────────────────────

export interface Turn { speaker: string; speakerKey?: string | null; time: string | null; text: string }

function parseTurnSeconds(time: string | null): number | null {
  if (!time) return null;
  const nums = time.split(":").map((part) => Number(part));
  if (nums.some((n) => Number.isNaN(n)) || (nums.length !== 2 && nums.length !== 3)) return null;
  return nums.reduce((acc, n) => acc * 60 + n, 0);
}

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

/** "m:ss" or "h:mm:ss" to seconds. Rejects invalid minute/second components (>= 60). */
export function turnSeconds(time: string | null): number | null {
  if (!time) return null;
  const parts = time.split(":").map(Number);
  if (parts.length < 2 || parts.length > 3 || parts.some((n) => !Number.isInteger(n) || n < 0)) return null;
  if (parts[parts.length - 1]! >= 60) return null;
  if (parts.length === 3 && parts[1]! >= 60) return null;
  return parts.reduce((acc, n) => acc * 60 + n, 0);
}

// ── markdown renderer (headings, nested lists, checkboxes, lead-ins, stamps) ─

const INLINE_TOKEN_RE = /(\*\*[^*]+\*\*|\*[^*\n]+\*|`[^`]+`|\[\d{1,3}:\d{2}(?::\d{2})?(?:\s*[–—-]\s*\d{1,3}:\d{2}(?::\d{2})?)?\]|\(\d{1,3}:\d{2}(?::\d{2})?\))/g;

/** Inline bold, italic, code, bold lead-ins on list items, and clickable timestamp chips. */
function inline(text: string, onStamp?: (s: number) => void, opts?: { detectLead?: boolean }): ReactNode[] {
  const parts = text.split(INLINE_TOKEN_RE);
  return parts.map((part, i) => {
    if (!part) return <Fragment key={i} />;
    if (part.startsWith("**") && part.endsWith("**") && part.length > 4) {
      const inner = part.slice(2, -2);
      const isLead = Boolean(
        opts?.detectLead &&
        i === 1 &&
        parts[0] === "" &&
        inner.length >= 1 &&
        inner.length <= 45 &&
        (inner.endsWith(":") || /^\s*[:—–-]/.test(parts[2] ?? "")),
      );
      return <b key={i} className={isLead ? "md-lead" : undefined}>{inner}</b>;
    }
    if (part.startsWith("*") && part.endsWith("*") && part.length > 2) {
      return <em key={i}>{part.slice(1, -1)}</em>;
    }
    if (part.startsWith("`") && part.endsWith("`") && part.length > 2) {
      return <code key={i}>{part.slice(1, -1)}</code>;
    }
    const br = /^\[(\d{1,3}:\d{2}(?::\d{2})?)(?:\s*([–—-])\s*(\d{1,3}:\d{2}(?::\d{2})?))?\]$/.exec(part);
    if (br) {
      const startTs = br[1]!;
      const dash = br[2];
      const endTs = br[3];
      const sec = turnSeconds(startTs);
      const endSec = endTs ? turnSeconds(endTs) : 0;
      if (sec != null && (endTs == null || endSec != null)) {
        const display = endTs ? `${startTs}${dash}${endTs}` : startTs;
        return onStamp
          ? <button key={i} type="button" className="md-ts md-stamp" onClick={() => onStamp(sec)} aria-label={`${display}, show in transcript`}>{display}</button>
          : <span key={i} className="md-ts md-stamp">{display}</span>;
      }
      return <Fragment key={i}>{part}</Fragment>;
    }
    const pr = /^\((\d{1,3}:\d{2}(?::\d{2})?)\)$/.exec(part);
    if (pr) {
      const ts = pr[1]!;
      const sec = turnSeconds(ts);
      if (sec != null) {
        return onStamp
          ? <button key={i} type="button" className="md-ts md-stamp" onClick={() => onStamp(sec)} aria-label={`${ts}, show in transcript`}>{ts}</button>
          : <span key={i} className="md-ts md-stamp">{ts}</span>;
      }
      return <Fragment key={i}>{part}</Fragment>;
    }
    return <Fragment key={i}>{part}</Fragment>;
  });
}

type SubListGroup = { type: "ul" | "ol"; items: ReactNode[] };
type ListEntry = { key: number; className?: string; content: ReactNode; children: SubListGroup[] };
type ListGroup = { type: "ul" | "ol"; entries: ListEntry[] };

export function Markdown({ text, onStamp, ledeFirst }: { text: string; onStamp?: (s: number) => void; ledeFirst?: boolean }) {
  const blocks: ReactNode[] = [];
  let list: ListGroup | null = null;
  let awaitingLede = false;

  const renderEntry = (entry: ListEntry) => (
    <li key={entry.key} className={entry.className}>
      {entry.content}
      {entry.children.map((sub, si) => (
        sub.type === "ol"
          ? <ol key={si}>{sub.items}</ol>
          : <ul key={si}>{sub.items}</ul>
      ))}
    </li>
  );

  const flush = () => {
    if (!list) return;
    const rendered = list.entries.map(renderEntry);
    blocks.push(
      list.type === "ol"
        ? <ol key={`l${blocks.length}`}>{rendered}</ol>
        : <ul key={`l${blocks.length}`}>{rendered}</ul>,
    );
    list = null;
  };

  text.split("\n").forEach((raw, i) => {
    const indent = raw.match(/^[ \t]*/)?.[0].replace(/\t/g, "  ").length ?? 0;
    const line = raw.trim();
    if (!line) {
      flush();
      return;
    }

    const h = /^(#{1,4})\s+(.*)$/.exec(line);
    if (h) {
      flush();
      const level = h[1]!.length;
      const headingText = h[2]!.trim();
      if (level <= 2) {
        blocks.push(<h2 key={`h${i}`} className="md-h2">{inline(headingText, onStamp)}</h2>);
        awaitingLede = /^(overview|summary)$/i.test(headingText);
      } else {
        blocks.push(<h3 key={`h${i}`} className="md-h3">{inline(headingText, onStamp)}</h3>);
        awaitingLede = false;
      }
      return;
    }

    const box = /^[-*+]\s+\[([ xX])\]\s+(.*)$/.exec(line);
    const ul = !box ? /^[-*+•]\s+(.*)$/.exec(line) : null;
    const ol = !box && !ul ? /^(\d+)[.)]\s+(.*)$/.exec(line) : null;
    if (box || ul || ol) {
      awaitingLede = false;
      const kind: "ul" | "ol" = ol ? "ol" : "ul";
      const entry: ListEntry = box
        ? {
            key: i,
            className: "md-check" + (box[1] !== " " ? " done" : ""),
            content: (
              <>
                <span className="md-box" aria-hidden="true">{box[1] !== " " && <Icons.check />}</span>
                <span>{inline(box[2]!, onStamp, { detectLead: true })}</span>
              </>
            ),
            children: [],
          }
        : ul
          ? { key: i, content: inline(ul[1]!, onStamp, { detectLead: true }), children: [] }
          : { key: i, content: inline(ol![2]!, onStamp, { detectLead: true }), children: [] };

      if (indent >= 2 && list && list.entries.length > 0) {
        const parent = list.entries[list.entries.length - 1]!;
        if (!parent.className?.includes("md-check")) {
          const lastSub = parent.children[parent.children.length - 1];
          const childNode = <li key={entry.key} className={entry.className}>{entry.content}</li>;
          if (lastSub && lastSub.type === kind) {
            lastSub.items.push(childNode);
          } else {
            parent.children.push({ type: kind, items: [childNode] });
          }
          return;
        }
      }

      if (list && list.type !== kind) flush();
      if (!list) list = { type: kind, entries: [] };
      list.entries.push(entry);
      return;
    }

    flush();
    const isLede = Boolean((ledeFirst && blocks.length === 0) || awaitingLede);
    awaitingLede = false;
    blocks.push(
      <p key={`p${i}`} className={isLede ? "md-lede" : undefined}>
        {inline(line, onStamp)}
      </p>,
    );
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

interface SpeakerRosterItem {
  key: string;
  label: string;
  state: "confirmed" | "suggested" | "unknown";
  displayName: string | null;
  email: string | null;
  confidence: number | null;
  voiceKnown: boolean;
  reason: string | null;
}

function LiveMeetingElapsedText({ live }: { live: LiveMeeting }) {
  const now = useMeetingsNow();
  return <>{liveElapsed(live, now)}</>;
}

function LiveMeetingAutoStopBanner({
  live,
  busy,
  onKeepRecording,
}: {
  live: LiveMeeting;
  busy: boolean;
  onKeepRecording: () => void;
}) {
  const now = useMeetingsNow();
  const stopIn = autoStopLeft(live, now);
  if (stopIn == null) return null;
  return (
    <div className="mp-alert mp-autostop" role="status">
      <span>{autoStopHeadline(live)}. Recording stops in <b className="mp-count">{stopIn}s</b>.</span>
      <button type="button" className="btn s sm" onClick={onKeepRecording} disabled={busy}>Keep recording</button>
    </div>
  );
}

function LiveRecordingAlerts({
  audioHealth,
  error,
  actionError,
}: {
  audioHealth?: string | null;
  error?: string | null;
  actionError?: string | null;
}) {
  const liveAlert = error ?? audioHealth;
  return (
    <>
      {liveAlert && <p className="mp-alert">{liveAlert}</p>}
      {actionError && <p className="mp-alert" role="alert">{actionError}</p>}
    </>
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
  openSeq,
  backLabel,
  onBack,
  onDirtyChange,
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
  /** Increments on explicit open requests so reopening selects initialTab even if id matches. */
  openSeq?: number;
  /** Open a company, folder or tag (leaves the meeting page). */
  onOpenScope?: (s: Scope) => void;
  /** Tags or folder changed: reload the snapshot. */
  onAutoTagged?: () => void;
  backLabel: string;
  onBack: () => void;
  onDirtyChange?: (dirty: boolean) => void;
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
  // A moment to show in the transcript (from an action item, bookmark, note stamp, or answer).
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
  const [hoveredSpeaker, setHoveredSpeaker] = useState<string | null>(null);
  const [pinnedSpeaker, setPinnedSpeaker] = useState<string | null>(null);
  const spksRef = useRef<HTMLDivElement>(null);
  const detailSeq = useRef(0);
  const meetingEpochRef = useRef(0);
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
  const [screenUi, setScreenUi] = useState<{
    focusedSceneId: string | null;
    capturing: boolean;
    notice: string | null;
  }>({ focusedSceneId: null, capturing: false, notice: null });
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

  // The saved record can appear only after recording starts, so ask again as
  // the live phase moves on and whenever a new shared screen is captured.
  const livePhaseHere = isLiveRecording || isLiveProcessing ? live?.phase : undefined;
  const liveLatestSceneId = live?.latestScreenScene?.id ?? null;
  useEffect(() => {
    if (!livePhaseHere) return;
    void load();
  }, [livePhaseHere, liveLatestSceneId, load]);

  const notesDraftRevRef = useRef(0);
  const titleDraftRevRef = useRef(0);
  const editorDirty = computeMeetingDraft(id, m, {
    editingNotes,
    userNotesDraft,
    postNotesDraft,
    notesRev: 0,
    editingTitle,
    titleDraft,
    titleRev: 0,
  }) !== null;
  const notesDraftConflict = editingNotes
    && hasNotesDraftConflict(id, m, userNotesDraft, postNotesDraft);
  const initNavRef = useRef<{ tab: Tab; query: string }>({
    tab: initialTab ?? "notes",
    query: initialQuery ?? "",
  });
  const lastOpenSeqRef = useRef<number | undefined>(openSeq);
  useEffect(() => {
    initNavRef.current = { tab: initialTab ?? "notes", query: initialQuery ?? "" };
  }, [initialTab, initialQuery]);

  useEffect(() => {
    onDirtyChange?.(editorDirty);
  }, [editorDirty, onDirtyChange]);

  useEffect(() => () => {
    onDirtyChange?.(false);
  }, [onDirtyChange]);

  useEffect(() => {
    if (flashTimer.current != null) { clearTimeout(flashTimer.current); flashTimer.current = null; }
    if (ruleOfferTimer.current != null) { clearTimeout(ruleOfferTimer.current); ruleOfferTimer.current = null; }
    const savedDraft = getInitialMeetingDraft(id);
    notesDraftRevRef.current = savedDraft.notesRev;
    titleDraftRevRef.current = savedDraft.titleRev;
    if (savedDraft.editingNotes) {
      setActiveNotesBase(id, { userNotes: savedDraft.baseUserNotes, postMeetingNotes: savedDraft.basePostNotes });
    } else {
      clearActiveNotesBase(id);
    }
    setBusyAction(false);
    setRegenerating(false);
    setNotesBusy(false);
    setAutoTagging(false);
    setM(null); setError(null); setTab(initNavRef.current.tab); setQuery(initNavRef.current.query); setDetails(false); setFlash(null);
    setEditingTitle(savedDraft.editingTitle);
    setTitleDraft(savedDraft.titleDraft);
    setEditingNotes(savedDraft.editingNotes);
    setUserNotesDraft(savedDraft.userNotesDraft);
    setPostNotesDraft(savedDraft.postNotesDraft);
    setRenamingSpeaker(null); setHoveredSpeaker(null); setPinnedSpeaker(null);
    setRegenTemplateId(""); setRuleOfferState(null); setScreenUi({ focusedSceneId: null, capturing: false, notice: null });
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
      meetingEpochRef.current += 1;
      if (flashTimer.current != null) { clearTimeout(flashTimer.current); flashTimer.current = null; }
      if (ruleOfferTimer.current != null) { clearTimeout(ruleOfferTimer.current); ruleOfferTimer.current = null; }
      unsub();
    };
  }, [id, load, loadRecipes]);

  useEffect(() => {
    if (openSeq === undefined || openSeq === lastOpenSeqRef.current) return;
    lastOpenSeqRef.current = openSeq;
    setTab(initialTab ?? "notes");
    setQuery(initialQuery ?? "");
    if (scroller.current) scroller.current.scrollTop = 0;
  }, [openSeq, initialTab, initialQuery]);

  useEffect(() => {
    if (!copied) return;
    const t = setTimeout(() => setCopied(null), 1400);
    return () => clearTimeout(t);
  }, [copied]);

  useEffect(() => {
    if (pinnedSpeaker === null && renamingSpeaker === null && hoveredSpeaker === null) return;
    const onDown = (e: PointerEvent) => {
      if (spksRef.current && !spksRef.current.contains(e.target as Node)) {
        setPinnedSpeaker(null);
        setHoveredSpeaker(null);
        setRenamingSpeaker(null);
      }
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        setPinnedSpeaker(null);
        setHoveredSpeaker(null);
        setRenamingSpeaker(null);
      }
    };
    document.addEventListener("pointerdown", onDown);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      document.removeEventListener("keydown", onKey);
    };
  }, [pinnedSpeaker, renamingSpeaker, hoveredSpeaker]);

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
  const autoTag = async () => {
    if (!item || autoTagging) return;
    const opEpoch = meetingEpochRef.current;
    setAutoTagging(true);
    setOrgError(null);
    try {
      const res = await enqueueAutoTag(item.id, item.tags ?? [], () => call("org.autoTag", { itemId: item.id }));
      if (opEpoch !== meetingEpochRef.current) return;
      const seq = ++feedbackSeq.current;
      if (!res.ok) { setAutoTagFeedback({ kind: "error", seq }); return; }
      setAutoTagFeedback(res.added.length ? { kind: "added", tags: res.added, seq } : { kind: "none", seq });
      reloadOrg();
    } finally {
      if (opEpoch === meetingEpochRef.current) setAutoTagging(false);
    }
  };
  const editItemTags = async (transform: (current: string[]) => string[]) => {
    if (!item) return;
    const opEpoch = meetingEpochRef.current;
    setOrgError(null);
    const res = await enqueueTagEdit(item.id, item.tags ?? [], transform, (next) => call("org.setTags", { itemId: item.id, tags: next }));
    if (opEpoch !== meetingEpochRef.current) return;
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
  const screenScenes = useMemo<MeetingScreenScene[]>(() => m?.screenScenes ?? [], [m?.screenScenes]);
  const correlatedTurns = useMemo<CorrelatedTranscriptTurn[]>(() => {
    const rows: CorrelatedTranscriptTurn[] = [];
    for (const t of turns) {
      const sec = parseTurnSeconds(t.time);
      if (sec !== null) {
        rows.push({ speaker: t.speaker, seconds: sec, text: t.text });
      }
    }
    return rows;
  }, [turns]);
  const scenesBeforeTurn = useMemo(() => {
    const map = new Map<number, MeetingScreenScene[]>();
    if (q || screenScenes.length === 0 || shownTurns.length === 0) return map;
    for (const scene of screenScenes) {
      let idx = shownTurns.findIndex((t) => {
        const sec = parseTurnSeconds(t.time);
        return sec !== null && sec >= scene.startedAtSeconds - 2;
      });
      if (idx < 0) idx = shownTurns.length - 1;
      const list = map.get(idx) ?? [];
      list.push(scene);
      map.set(idx, list);
    }
    return map;
  }, [q, screenScenes, shownTurns]);
  const applyScreenCaptureResult = useCallback(async (
    res: { ok: boolean; scene?: MeetingScreenScene | null; error?: string | null },
    opEpoch: number,
  ) => {
    if (opEpoch !== meetingEpochRef.current) return;
    if (res.ok && res.scene) {
      const sceneId = res.scene.id;
      setScreenUi((prev) => ({ ...prev, focusedSceneId: sceneId }));
      setTab("screens");
      await load();
      return;
    }
    const msg = res.error ?? "No active share or window could be captured.";
    setScreenUi((prev) => ({ ...prev, notice: msg }));
  }, [load]);

  const handleCaptureScreenNow = useCallback(async () => {
    if (!meetings?.captureScreenNow || screenUi.capturing) return;
    const opEpoch = meetingEpochRef.current;
    setScreenUi((prev) => ({ ...prev, capturing: true, notice: null }));
    try {
      const res = await meetings.captureScreenNow();
      await applyScreenCaptureResult(res, opEpoch);
    } catch (err) {
      if (opEpoch !== meetingEpochRef.current) return;
      const msg = errorText(err);
      setScreenUi((prev) => ({ ...prev, notice: msg }));
    } finally {
      if (opEpoch === meetingEpochRef.current) {
        setScreenUi((prev) => ({ ...prev, capturing: false }));
      }
    }
  }, [meetings, screenUi.capturing, applyScreenCaptureResult]);
  const speakers = useMemo(() => [...new Set(turns.map((t) => t.speaker).filter(Boolean))], [turns]);
  const speakerIndexByName = useMemo(
    () => new Map(speakers.map((s, idx) => [s, idx])),
    [speakers],
  );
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
  const speakerChipKeyByLabel = useMemo(() => {
    const map = new Map<string, string>();
    for (const ch of speakerChips) {
      if (!map.has(ch.label)) map.set(ch.label, ch.key);
    }
    return map;
  }, [speakerChips]);

  const people = useMemo(
    () => (m ? (m.people.length ? m.people : m.organizer ? [{ name: m.organizer, email: null }] : []) : []),
    [m],
  );

  const speakerRoster = useMemo<SpeakerRosterItem[]>(() => {
    const statusByKey = new Map<string, SpeakerVoiceStatus>(
      (m?.speakerStatuses ?? []).map((st) => [st.speakerKey, st]),
    );
    return speakerChips.map((ch) => {
      const st = statusByKey.get(ch.key);
      const targetName = (st?.displayName ?? ch.label).trim();
      const matchedPerson = people.find(
        (p) =>
          (st?.email && p.email?.toLowerCase() === st.email.toLowerCase()) ||
          (p.name && p.name.toLowerCase() === targetName.toLowerCase()),
      );
      if (st) {
        return {
          key: ch.key,
          label: ch.label,
          state: st.state,
          displayName: st.displayName ?? null,
          email: st.email ?? matchedPerson?.email ?? null,
          confidence: st.confidence ?? null,
          voiceKnown: st.voiceKnown,
          reason: st.reason ?? null,
        };
      }
      const isGeneric = /^speaker\s+\d+$/i.test(ch.label.trim());
      return {
        key: ch.key,
        label: ch.label,
        state: isGeneric ? "unknown" : "confirmed",
        displayName: isGeneric ? null : ch.label,
        email: isGeneric ? null : (matchedPerson?.email ?? null),
        confidence: null,
        voiceKnown: false,
        reason: null,
      };
    });
  }, [speakerChips, m?.speakerStatuses, people]);

  const speakerByKey = useMemo(
    () => new Map(speakerRoster.map((sp) => [sp.key, sp])),
    [speakerRoster],
  );

  // Scroll to the turn that holds the moment.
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
        sc.scrollTo?.({ top: Math.max(0, sc.scrollTop + r.top - box.top - offset), behavior: reducedMotion() ? "auto" : "smooth" });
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
      setPinnedSpeaker(detail.key);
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

  const run = (p: Promise<unknown>) => {
    const opEpoch = meetingEpochRef.current;
    return p.catch((e) => {
      if (opEpoch === meetingEpochRef.current) setError(errorText(e));
    });
  };

  const cancelEmptyTitleEdit = () => {
    if (!m) return;
    titleDraftRevRef.current += 1;
    setEditingTitle(false);
    updateDraftEntry(m.id, m, {
      editingNotes,
      userNotesDraft,
      postNotesDraft,
      notesRev: notesDraftRevRef.current,
      editingTitle: false,
      titleDraft: "",
      titleRev: titleDraftRevRef.current,
    });
  };

  const finishTitleUpdate = (
    updated: MeetingUpdateResult,
    savingId: string,
    savingEpoch: number,
    savingRev: number,
  ) => {
    if (isMeetingNotesConflict(updated)) {
      if (savingEpoch === meetingEpochRef.current) {
        detailSeq.current += 1;
        setM(updated.latest);
      }
      return;
    }
    clearSavedDraftRevision(savingId, "title", savingRev);
    if (savingEpoch !== meetingEpochRef.current) return;
    detailSeq.current += 1;
    setM(updated);
    if (titleDraftRevRef.current === savingRev) setEditingTitle(false);
  };

  const saveTitle = async () => {
    if (busyAction) return;
    if (!m) { setEditingTitle(false); return; }
    const next = titleDraft.trim();
    if (!next || next === m.title) {
      cancelEmptyTitleEdit();
      return;
    }
    const savingId = m.id;
    const savingEpoch = meetingEpochRef.current;
    const savingRev = titleDraftRevRef.current;
    setBusyAction(true);
    setError(null);
    try {
      const updated = await call("meetings.update", { id: savingId, customTitle: next });
      finishTitleUpdate(updated, savingId, savingEpoch, savingRev);
    } catch (e) {
      if (savingEpoch === meetingEpochRef.current) setError(errorText(e));
    } finally {
      if (savingEpoch === meetingEpochRef.current) setBusyAction(false);
    }
  };

  const finishNotesUpdate = (
    updated: MeetingUpdateResult,
    savingId: string,
    savingEpoch: number,
    savingRev: number,
  ) => {
    if (isMeetingNotesConflict(updated)) {
      syncMatchedNotesBase(savingId, updated.latest, userNotesDraft, postNotesDraft);
      if (savingEpoch === meetingEpochRef.current) {
        const hasDiverged = hasNotesDraftConflict(savingId, updated.latest, userNotesDraft, postNotesDraft);
        detailSeq.current += 1;
        setM(updated.latest);
        setError(hasDiverged ? NOTES_CONFLICT_ERROR : NOTES_MATCHED_RETRY_NOTICE);
      }
      return;
    }
    clearSavedDraftRevision(savingId, "notes", savingRev);
    if (savingEpoch !== meetingEpochRef.current) return;
    detailSeq.current += 1;
    setM(updated);
    if (notesDraftRevRef.current === savingRev) setEditingNotes(false);
  };

  const saveNotes = async () => {
    if (!m || busyAction) return;
    const expectedBase = getEffectiveExpectedNotesBase(m.id, m, userNotesDraft, postNotesDraft);
    if (hasNotesDraftConflict(m.id, m, userNotesDraft, postNotesDraft, expectedBase)) {
      setError(NOTES_CONFLICT_ERROR);
      return;
    }
    const savingId = m.id;
    const savingEpoch = meetingEpochRef.current;
    const savingRev = notesDraftRevRef.current;
    setBusyAction(true);
    setError(null);
    try {
      const updated = await call("meetings.update", {
        id: savingId,
        userNotes: userNotesDraft,
        postMeetingNotes: postNotesDraft,
        expectedUserNotes: expectedBase.userNotes,
        expectedPostMeetingNotes: expectedBase.postMeetingNotes,
      });
      finishNotesUpdate(updated, savingId, savingEpoch, savingRev);
    } catch (e) {
      if (savingEpoch === meetingEpochRef.current) setError(errorText(e));
    } finally {
      if (savingEpoch === meetingEpochRef.current) setBusyAction(false);
    }
  };

  const toggleActionItem = async (a: MeetingDetail["actionItems"][number]) => {
    if (!m || busyAction) return;
    const opEpoch = meetingEpochRef.current;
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
      if (opEpoch !== meetingEpochRef.current) return;
      detailSeq.current += 1;
      setM(updated);
    } catch (e) {
      if (opEpoch === meetingEpochRef.current) setError(errorText(e));
    } finally {
      if (opEpoch === meetingEpochRef.current) setBusyAction(false);
    }
  };

  const regenBlocked = regenerating || isLiveRecording || isLiveProcessing || Boolean(m?.isEnhancingNotes);

  const regenerateNotes = async (overrideTemplateId?: string) => {
    if (!m || regenBlocked) return;
    const opEpoch = meetingEpochRef.current;
    const effectiveTemplate = overrideTemplateId !== undefined ? overrideTemplateId : regenTemplateId;
    if (overrideTemplateId !== undefined) setRegenTemplateId(overrideTemplateId);
    setRegenerating(true);
    setError(null);
    try {
      const updated = await call("meetings.regenerateNotes", {
        id: m.id,
        templateId: effectiveTemplate || null,
      });
      if (opEpoch !== meetingEpochRef.current) return;
      detailSeq.current += 1;
      setM(updated);
    } catch (e) {
      if (opEpoch === meetingEpochRef.current) setError(errorText(e));
    } finally {
      if (opEpoch === meetingEpochRef.current) setRegenerating(false);
    }
  };

  const confirmSpeaker = async (speakerKey: string, label: string) => {
    if (!m || busyAction) return;
    const clean = label.trim();
    if (!clean) return;
    const opEpoch = meetingEpochRef.current;
    setBusyAction(true);
    setError(null);
    try {
      const updated = await call("meetings.renameSpeaker", {
        id: m.id,
        speakerKey,
        label: clean,
        confirmVoice: true,
      });
      if (opEpoch !== meetingEpochRef.current) return;
      detailSeq.current += 1;
      setM(updated);
      setHoveredSpeaker(null);
      setPinnedSpeaker(null);
      setRenamingSpeaker(null);
      setSpeakerDraft("");
    } catch (e) {
      if (opEpoch === meetingEpochRef.current) setError(errorText(e));
    } finally {
      if (opEpoch === meetingEpochRef.current) setBusyAction(false);
    }
  };

  const submitSpeakerRename = async () => {
    if (!m || !renamingSpeaker || busyAction) return;
    const opEpoch = meetingEpochRef.current;
    const clean = speakerDraft.trim();
    setBusyAction(true);
    setError(null);
    try {
      const updated = await call("meetings.renameSpeaker", {
        id: m.id,
        speakerKey: renamingSpeaker.key,
        label: clean,
        ...(clean ? { confirmVoice: true } : {}),
      });
      if (opEpoch !== meetingEpochRef.current) return;
      detailSeq.current += 1;
      setM(updated);
      setRenamingSpeaker(null);
      setPinnedSpeaker(null);
      setHoveredSpeaker(null);
      setSpeakerDraft("");
    } catch (e) {
      if (opEpoch === meetingEpochRef.current) setError(errorText(e));
    } finally {
      if (opEpoch === meetingEpochRef.current) setBusyAction(false);
    }
  };

  const handleAppleNotes = async () => {
    if (!m || notesBusy) return;
    const opEpoch = meetingEpochRef.current;
    setNotesBusy(true);
    setError(null);
    try {
      if (m.appleNotesSynced) {
        await call("appleNotes.openNote", { id });
      } else {
        const res = await call("appleNotes.syncMeeting", { id });
        if (opEpoch !== meetingEpochRef.current) return;
        if (!res.ok) {
          setError(res.error ?? "Could not back up this meeting to Apple Notes.");
          return;
        }
        setM((prev) => (prev ? { ...prev, appleNotesSynced: true } : prev));
        setCopied("appleNotes");
      }
    } catch (e) {
      if (opEpoch === meetingEpochRef.current) setError(errorText(e));
    } finally {
      if (opEpoch === meetingEpochRef.current) setNotesBusy(false);
    }
  };

  if (error && !m && !isLiveRecording) {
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

  const fallbackTitle = isLiveRecording ? live?.title || "Current recording" : "Meeting";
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
  const dest = meetingDestination(item, folders, companies);
  const itemTags = localTags;
  const meetingTagsEnabled = Boolean(m?.meetingTagsEnabled);
  const hasDock = Boolean(m && m.id === id && m.transcript);

  const isRecordingThis = Boolean(meetings?.recording && meetings.data?.live?.meetingId === id);
  const canContinueHere = Boolean(m?.canContinue ?? true)
    && !meetings?.recording
    && meetings?.data?.live?.phase !== "processing";
  const handleContinue = async () => {
    if (busyAction || meetings?.busy) return;
    if (editorDirty) {
      setError("Save or cancel your edits before continuing this meeting.");
      return;
    }
    const opEpoch = meetingEpochRef.current;
    setBusyAction(true);
    setError(null);
    try {
      const err = await continueMeetingCall(meetings, id);
      if (opEpoch === meetingEpochRef.current && err) setError(err);
    } catch (e) {
      if (opEpoch === meetingEpochRef.current) setError(errorText(e));
    } finally {
      if (opEpoch === meetingEpochRef.current) setBusyAction(false);
    }
  };

  const fallbackMoreEntries: MenuEntry[] = m ? [
    ...(m.transcript
      ? [{
          type: "item" as const,
          label: `Show in ${fileManagerName()}`,
          icon: <Icons.folder />,
          onSelect: () => run(call("meetings.revealFile", { id })),
        }]
      : []),
    ...(!isWindowsPlatform()
      ? [{
          type: "item" as const,
          label: copied === "appleNotes" ? "Backed up to Apple Notes" : m.appleNotesSynced ? "Open in Apple Notes" : "Back up to Apple Notes",
          icon: copied === "appleNotes" ? <Icons.check /> : <Icons.note />,
          disabled: notesBusy,
          onSelect: () => { void handleAppleNotes(); },
        }]
      : []),
  ] : [];

  const regenMenuEntries: MenuEntry[] = [
    { type: "label", label: "Note template" },
    {
      type: "radio",
      value: regenTemplateId,
      options: [
        { value: "", label: "Default template" },
        ...templates.map((tpl) => ({ value: tpl.id, label: tpl.name })),
      ],
      onValueChange: (v: string) => {
        void regenerateNotes(v);
      },
    },
    ...(onOpenAISettings
      ? [
          { type: "separator" as const },
          {
            type: "item" as const,
            label: "AI engine settings…",
            icon: <Icons.cpu />,
            onSelect: onOpenAISettings,
          },
        ]
      : []),
  ];

  const unmatchedPeople = people.filter((p) => {
    const email = p.email?.toLowerCase();
    const name = p.name?.toLowerCase();
    if (!email && !name) return false;
    return !speakerRoster.some((sp) => {
      if (sp.state === "unknown") return false;
      if (email && sp.email?.toLowerCase() === email) return true;
      const dn = (sp.displayName ?? sp.label).toLowerCase();
      return Boolean(name && dn === name);
    });
  }).slice(0, 4);

  const enhancedHasOverview = Boolean(m?.enhancedNotes && /^\s*#{1,2}\s+(?:overview|summary)\b/i.test(m.enhancedNotes));
  const renderedEnhancedNotes = m?.enhancedNotes
    ? (m.actionItems.length > 0 ? stripDuplicateActionItemsSection(m.enhancedNotes) : m.enhancedNotes)
    : "";

  return (
    <section className={"md-shell" + (hasDock ? " has-dock" : "")} aria-busy={!m && !isLiveRecording}>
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
                    className="btn g sm md-continue"
                    disabled={busyAction || Boolean(meetings?.busy) || editorDirty}
                    title={editorDirty ? "Save or cancel your edits before continuing this meeting." : undefined}
                    onClick={() => void handleContinue()}
                  >
                    <Icons.mic />
                    Continue
                  </button>
                )}
                {m.hasAudio && <IconAction label="Play audio" onClick={() => run(call("meetings.openAudio", { id }))}><Icons.play /></IconAction>}
                {item ? (
                  <ItemMenu
                    item={item}
                    folders={folders}
                    showTags={meetingTagsEnabled}
                    appleNotes={!isWindowsPlatform() ? {
                      synced: Boolean(m.appleNotesSynced),
                      copied: copied === "appleNotes",
                      busy: notesBusy,
                      onSelect: () => { void handleAppleNotes(); },
                    } : undefined}
                    onNewFolder={() => onNewFolder(item)}
                    onEditTags={() => onEditTags(item)}
                    onAutoTag={() => void autoTag()}
                    onDelete={onDelete}
                  />
                ) : (
                  <MenuSpecButton spec={{ entries: fallbackMoreEntries }} triggerClassName="md-ia" ariaLabel="More actions" />
                )}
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
                  disabled={busyAction}
                  value={titleDraft}
                  onChange={(e) => {
                    const val = e.target.value;
                    titleDraftRevRef.current += 1;
                    setTitleDraft(val);
                    updateDraftEntry(id, m, {
                      editingNotes,
                      userNotesDraft,
                      postNotesDraft,
                      notesRev: notesDraftRevRef.current,
                      editingTitle: true,
                      titleDraft: val,
                      titleRev: titleDraftRevRef.current,
                    });
                  }}
                  onBlur={() => void saveTitle()}
                  onKeyDown={(e) => {
                    if (e.key === "Enter") { e.preventDefault(); void saveTitle(); }
                    if (e.key === "Escape") {
                      e.preventDefault();
                      titleDraftRevRef.current += 1;
                      setEditingTitle(false);
                      updateDraftEntry(id, m, {
                        editingNotes,
                        userNotesDraft,
                        postNotesDraft,
                        notesRev: notesDraftRevRef.current,
                        editingTitle: false,
                        titleDraft: "",
                        titleRev: titleDraftRevRef.current,
                      });
                    }
                  }}
                  aria-label="Meeting title"
                />
              ) : (
                <button
                  type="button"
                  className="md-title-btn"
                  data-tip="Click to rename meeting"
                  onClick={() => {
                    if (!m) return;
                    setTitleDraft(m.title);
                    setEditingTitle(true);
                  }}
                >
                  {m?.title ?? item?.title ?? fallbackTitle}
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

            {m && (() => {
              const nonSelf = people.filter((p) => !p.email || !selfEmails?.has(p.email.toLowerCase()));
              const hasSelf = people.some((p) => !!p.email && selfEmails?.has(p.email.toLowerCase()));
              const shownPeople = nonSelf.slice(0, 4);
              const overflowPeople = nonSelf.slice(4);
              const hasPeopleSection = nonSelf.length > 0 || hasSelf;

              const currentFolderId = m.folderId ?? item?.folderIds?.[0] ?? null;
              const currentFolder = currentFolderId ? folders.find((f) => f.id === currentFolderId) : undefined;
              const topSugg = !currentFolderId ? item?.suggestions?.[0] : undefined;
              const meetingCompanies = (item?.companyIds ?? [])
                .map((cid) => companies.find((c) => (c.id || `co_dom_${c.domain}`) === cid))
                .filter((c): c is CompanySummary => !!c);
              const singleEligibleCompany = meetingCompanies.length === 1 && meetingCompanies[0]!.count >= 2 ? meetingCompanies[0]! : undefined;

              const fileInto = async (folderId: string | null, folderName?: string) => {
                if (!m) return;
                const opEpoch = meetingEpochRef.current;
                await commitFolderAssignment(m.id, m.folderId, folderId);
                if (opEpoch !== meetingEpochRef.current) return;
                await load();
                if (opEpoch === meetingEpochRef.current && folderId && folderName && singleEligibleCompany?.ruleOffer) {
                  const cid = singleEligibleCompany.id || `co_dom_${singleEligibleCompany.domain}`;
                  setRuleOfferState({
                    companyId: cid,
                    companyName: singleEligibleCompany.name,
                    folderId,
                    folderName,
                    phase: "ask",
                  });
                }
              };

              const acceptSuggested = async () => {
                if (!m || !topSugg) return;
                if (topSugg.folderID) {
                  await fileInto(topSugg.folderID, topSugg.name);
                } else {
                  const opEpoch = meetingEpochRef.current;
                  const created = await call("org.createFolder", { name: topSugg.name, itemId: m.id });
                  if (opEpoch !== meetingEpochRef.current) return;
                  await load();
                  if (opEpoch === meetingEpochRef.current && created.folderId && singleEligibleCompany?.ruleOffer) {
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
                      f.name.trim().toLowerCase() === t.name.trim().toLowerCase(),
                  ),
              );
              const projectPickerEntries: MenuEntry[] = [
                ...(folders.length > 0
                  ? [
                      {
                        type: "radio" as const,
                        value: currentFolderId ?? "",
                        onValueChange: (v: string) => {
                          const target = folders.find((f) => f.id === v);
                          void fileInto(v || null, target?.name);
                        },
                        options: folders.map((f) => ({ value: f.id, label: f.name, icon: <FolderGlyph emoji={f.emoji} /> })),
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
                        icon: <Icons.x />,
                        onSelect: () => { void fileInto(null); },
                      },
                    ]
                  : []),
              ];

              const showFiledProjectInContext = Boolean(currentFolder && m.filedReason);
              const hasOrgContent = Boolean(
                dest.companies.length > 0 ||
                showFiledProjectInContext ||
                dest.folder ||
                (meetingTagsEnabled && item),
              );

              const voiceStatusForPerson = (p: { name: string | null; email: string | null }) =>
                (m.speakerStatuses ?? []).find(
                  (st) =>
                    (p.email && st.email?.toLowerCase() === p.email.toLowerCase()) ||
                    (p.name && st.displayName?.toLowerCase() === p.name.toLowerCase()),
                );

              return (
                <>
                  {(hasPeopleSection || hasOrgContent) && (
                    <div className="md-context" role="group" aria-label="People and organization">
                      {hasPeopleSection && (
                        <div className="md-people-inline" aria-label="People">
                          {shownPeople.length > 0 && (
                            <span className="md-faces" aria-hidden="true">
                              {shownPeople.map((p, i) => (
                                <PersonFace key={i} className="face md-face" name={p.name} email={p.email} letters={2} />
                              ))}
                            </span>
                          )}
                          <span className="md-people-names">
                            {shownPeople.map((p, i) => {
                              const key = (p.email?.toLowerCase() ?? p.name?.toLowerCase()) || "";
                              const organizer = !!m.organizer && (p.name === m.organizer || (!!p.email && p.email.split("@")[0] === m.organizer));
                              const pFirst = (p.name ?? "").trim().split(/\s+/)[0]?.toLowerCase() ?? "";
                              const matchedChip = speakerChips.find((sp) => {
                                const sl = sp.label.toLowerCase();
                                return (p.name && sl === p.name.toLowerCase()) || (pFirst.length >= 2 && sl.startsWith(pFirst));
                              });
                              const st = voiceStatusForPerson(p);
                              const tipText = [
                                p.email,
                                organizer ? "Organizer" : null,
                                st?.voiceKnown ? "Voice known" : null,
                              ].filter(Boolean).join(" · ") || undefined;
                              return (
                                <Fragment key={key || i}>
                                  {i > 0 && <span className="md-people-comma" aria-hidden="true">, </span>}
                                  <button
                                    type="button"
                                    className="md-person-link"
                                    data-ctx="person"
                                    data-ctx-id={key}
                                    data-speaker-key={matchedChip?.key ?? ""}
                                    onClick={() => key && onOpenPerson(key)}
                                    data-tip={tipText}
                                  >
                                    <span>{p.name ?? p.email?.split("@")[0]}</span>
                                    {p.email && p.name && <span className="sr-only">, {p.email}</span>}
                                  </button>
                                </Fragment>
                              );
                            })}
                            {overflowPeople.length > 0 && (
                              <span
                                className="md-person-more"
                                data-tip={overflowPeople.map((p) => p.name ?? p.email).filter(Boolean).join(", ")}
                              >
                                +{overflowPeople.length}
                              </span>
                            )}
                            {hasSelf && (
                              <>
                                {shownPeople.length > 0 && <span className="md-people-comma" aria-hidden="true">, </span>}
                                <span className="md-person-self" tabIndex={0} data-ctx="self-pill">You</span>
                              </>
                            )}
                          </span>
                        </div>
                      )}

                      {hasPeopleSection && hasOrgContent && <span className="md-sep" aria-hidden="true">·</span>}

                      {dest.companies.map((c) => {
                        const cid = c.id || c.domain;
                        return (
                          <button
                            key={cid}
                            type="button"
                            className="md-ctx-chip"
                            data-tip={`Automatic folder · Open ${c.name}`}
                            onClick={() => onOpenScope?.({ type: "company", domain: cid })}
                          >
                            <CompanyMark className="md-co" domain={c.domain} name={c.name} size={16} />
                            <span className="md-chip-n">{c.name}</span>
                          </button>
                        );
                      })}

                      {showFiledProjectInContext && currentFolder ? (
                        <Menu.Root>
                          <Menu.Trigger
                            className="md-ctx-chip"
                            data-tip={`Filed by ${m.filedReason} · Click to change`}
                          >
                            <FolderGlyph emoji={currentFolder.emoji} />
                            <span className="md-chip-n">{currentFolder.name}</span>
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
                      ) : dest.folder ? (
                        <button
                          type="button"
                          className="md-ctx-chip"
                          data-tip={`Project · Open ${dest.folder.name}`}
                          onClick={() => onOpenScope?.({ type: "folder", id: dest.folder!.id })}
                        >
                          <FolderGlyph emoji={dest.folder.emoji} />
                          <span className="md-chip-n">{dest.folder.name}</span>
                        </button>
                      ) : null}

                      {meetingTagsEnabled && item && (
                        <>
                          {itemTags.map((t) => (
                            <span key={t} className="md-chip md-tag">
                              <button type="button" className="md-tag-open" data-tip={`Open #${t}`} onClick={() => onOpenScope?.({ type: "tag", name: t })}>#{t}</button>
                              <button type="button" className="md-tag-x" aria-label={`Remove tag ${t}`} onClick={() => void editItemTags((cur) => cur.filter((x) => x.toLowerCase() !== t.toLowerCase()))}><Icons.x /></button>
                            </span>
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
                              className: "md-ctx-icon",
                              label: "Tags and folders",
                              tip: meetingTagTip(dest, autoTagFeedback),
                              tipSeq: autoTagFeedback?.seq,
                              busy: autoTagging,
                              onContextMenu: (e) => { e.preventDefault(); e.stopPropagation(); void autoTag(); },
                              children: autoTagFeedback?.kind === "added" && autoTagFeedback.tags.length ? <Icons.check /> : <Icons.tag />,
                            }}
                          />
                        </>
                      )}
                    </div>
                  )}

                  {ruleOfferState ? (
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
                  ) : topSugg ? (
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
                  ) : null}
                </>
              );
            })()}

            {orgError && <p className="md-err" role="alert">{orgError}</p>}
            {error && m && <p className="md-err" role="alert">{error}</p>}
          </header>

          {isLiveRecording && live && meetings && (
              <section className="md-live" aria-label="Live meeting recording">
                <div className="md-live-top">
                  <span className={"mc-rec" + (live.paused ? " paused" : "")} aria-hidden="true" />
                  <span className="md-live-status">{live.paused ? "Paused" : "Recording"}</span>
                  <span className="md-live-time"><LiveMeetingElapsedText live={live} /></span>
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
                    <button
                      type="button"
                      className="btn s sm"
                      onClick={() => void handleCaptureScreenNow()}
                      disabled={screenUi.capturing || Boolean(live.paused)}
                      data-tip="Capture and OCR active shared screen"
                      aria-label="Capture shared screen now"
                    >
                      <Icons.eye />
                      {screenUi.capturing ? "Capturing…" : "Capture screen"}
                    </button>
                    <button type="button" className="btn p sm" onClick={() => void meetings.stop()} disabled={meetings.busy}>
                      <span className="mp-sq" aria-hidden="true" />Stop
                    </button>
                  </div>
                </div>
                {(live.screenContextEnabled || live.screenShareActive || (live.screenSceneCount ?? 0) > 0 || screenUi.notice) && (
                  <div className="md-live-top">
                    {(live.screenShareActive || (live.screenSceneCount ?? 0) > 0) && (
                      <button
                        type="button"
                        className={"md-live-share" + (live.screenShareActive ? " is-active" : "")}
                        onClick={() => {
                          const latestId = live.latestScreenScene ? live.latestScreenScene.id : null;
                          if (latestId) setScreenUi((prev) => ({ ...prev, focusedSceneId: latestId }));
                          setTab("screens");
                        }}
                        data-tip="Open shared screens timeline"
                      >
                        <Icons.eye />
                        <span>
                          {live.screenShareActive
                            ? (live.screenSharePresenter ? `Sharing · ${live.screenSharePresenter}` : "Screen share")
                            : `${live.screenSceneCount ?? 0} screens captured`}
                        </span>
                      </button>
                    )}
                    {live.screenContextEnabled && (
                      <button
                        type="button"
                        className={"md-live-share" + (live.screenCapturePaused ? "" : " is-active")}
                        aria-pressed={Boolean(live.screenCapturePaused)}
                        onClick={() => void meetings.setScreenCapturePaused(!live.screenCapturePaused)}
                        data-tip={live.screenCapturePaused ? "Resume automatic screen capture" : "Pause automatic screen capture for this meeting"}
                      >
                        {live.screenCapturePaused ? <Icons.eyeOff /> : <Icons.eye />}
                        <span>{live.screenCapturePaused ? "Capture paused" : "Pause capture"}</span>
                      </button>
                    )}
                    {screenUi.notice && <p className="md-live-notice">{screenUi.notice}</p>}
                  </div>
                )}
                <LiveMeetingAutoStopBanner
                  live={live}
                  busy={meetings.busy}
                  onKeepRecording={() => void meetings.keepRecording()}
                />
                <LiveRecordingAlerts audioHealth={live.audioHealth} error={live.error} actionError={meetings.actionError} />
                <Notes key={live.startedAt ?? "idle"} initial={live.notes ?? ""} disabled={live.phase !== "recording" || meetings.busy} session={live.startedAt ?? null} />
              </section>
          )}

          {m && (
            <Tabs.Root className="md-tabs" value={tab} onValueChange={(v) => setTab(v as Tab)}>
              <div className="md-tabbar">
                <Tabs.List className="tabs">
                  <Tabs.Tab className="tab" value="notes">Notes</Tabs.Tab>
                  <Tabs.Tab className="tab" value="transcript">Transcript{turns.length ? <span className="tab-c">{turns.length}</span> : null}</Tabs.Tab>
                  {(screenScenes.length > 0 || isLiveRecording || tab === "screens") && (
                    <Tabs.Tab className="tab" value="screens">Screens{screenScenes.length ? <span className="tab-c">{screenScenes.length}</span> : null}</Tabs.Tab>
                  )}
                  <Tabs.Indicator className="tab-ind" />
                </Tabs.List>
                {tab === "notes" && (
                  <span className="md-tools">
                    {m.transcript && (
                      <div className="md-split">
                        <button
                          className="md-split-main"
                          type="button"
                          disabled={regenBlocked}
                          onClick={() => void regenerateNotes()}
                        >
                          <Icons.refresh />
                          <span>{regenerating ? "Regenerating…" : "Regenerate"}</span>
                        </button>
                        <Menu.Root>
                          <Menu.Trigger
                            className="md-split-chev"
                            aria-label="Choose note template"
                            data-tip="Choose note template"
                            disabled={regenBlocked}
                          >
                            <Icons.chevDown />
                          </Menu.Trigger>
                          <Menu.Portal>
                            <Menu.Positioner side="bottom" align="end" sideOffset={4} collisionPadding={8}>
                              <Menu.Popup className="menu">
                                <MenuSpecItems entries={regenMenuEntries} prefix="tpl" />
                              </Menu.Popup>
                            </Menu.Positioner>
                          </Menu.Portal>
                        </Menu.Root>
                      </div>
                    )}
                    {notesText && (
                      <IconAction
                        label={copied === "notes" ? "Copied" : "Copy notes"}
                        onClick={() => void copy("notes", notesText)}
                      >
                        {copied === "notes" ? <Icons.check /> : <Icons.copy />}
                      </IconAction>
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
                    <IconAction
                      label={copied === "transcript" ? "Copied" : "Copy transcript"}
                      onClick={() => void copy("transcript", turns.map((t) => `${t.speaker ? `${t.speaker}${t.time ? ` (${t.time})` : ""}: ` : ""}${t.text}`).join("\n\n"))}
                    >
                      {copied === "transcript" ? <Icons.check /> : <Icons.copy />}
                    </IconAction>
                  </span>
                )}
              </div>

              <Tabs.Panel value="notes" className="md-panel">
                {(() => {
                  const enhancing = Boolean(isLiveProcessing || m.isEnhancingNotes || regenerating);
                  return (
                    <>
                      {enhancing && (
                        <AIActivityBanner
                          active
                          title={isLiveProcessing
                            ? (live?.status ?? "Finishing transcript & meeting notes…")
                            : regenerating
                              ? "Regenerating meeting notes…"
                              : "Enhancing meeting notes…"}
                          engineLabel={isLiveProcessing ? (live?.aiEngineLabel ?? aiStatus?.resolvedMeetings?.label) : aiStatus?.resolvedMeetings?.label}
                          engineId={isLiveProcessing ? (live?.aiEngineId ?? aiStatus?.resolvedMeetings?.engineId) : aiStatus?.resolvedMeetings?.engineId}
                          phases={isLiveProcessing && live?.processing?.length ? live.processing : undefined}
                          fallbackWarning={null}
                          onSwitchEngine={onOpenAISettings}
                        />
                      )}
                      {!hasNotes && isLiveRecording && (
                        <div className="empty">The summary and action items appear here after the recording ends.</div>
                      )}
                      {!hasNotes && !enhancing && !isLiveRecording && (
                        <div className="empty">No notes for this meeting yet.{m.transcript ? " The transcript is under Transcript." : ""}</div>
                      )}
                    </>
                  );
                })()}
                {m.summary && !enhancedHasOverview && (
                  <section className="md-sec">
                    <h2 className="md-h">Summary</h2>
                    <Markdown text={m.summary} onStamp={turns.length ? showAt : undefined} ledeFirst />
                  </section>
                )}
                {renderedEnhancedNotes && (
                  <section className="md-sec">
                    {!/^\s*#/.test(renderedEnhancedNotes) && <h2 className="md-h">Notes</h2>}
                    <Markdown text={renderedEnhancedNotes} onStamp={turns.length ? showAt : undefined} />
                  </section>
                )}
                {m.actionItems.length > 0 && (
                  <section className="md-sec">
                    <h2 className="md-h">Action items</h2>
                    <ul className="md-todos">
                      {m.actionItems.map((a, i) => {
                        const dueLabel = formatActionDue(a.due);
                        return (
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
                            {(a.owner || dueLabel) && <small>{[a.owner, dueLabel].filter(Boolean).join(" · ")}</small>}
                          </span>
                          {a.seconds != null && <button className="md-ts md-stamp" type="button" onClick={() => showAt(a.seconds!)} data-tip="Show in the transcript" aria-label={`${stamp(a.seconds)}, show in transcript`}>{stamp(a.seconds)}</button>}
                        </li>
                        );
                      })}
                    </ul>
                  </section>
                )}
                {/* While recording, the live editor above is the only place to write notes. */}
                {!isLiveRecording && (
                <section className="md-sec">
                  <div className="ins-card-head">
                    <h2 className="md-h">Your notes</h2>
                    {!editingNotes && (
                      <button
                        type="button"
                        className="btn g sm"
                        onClick={() => {
                          const nextUser = m.userNotes ?? "";
                          const nextPost = m.postMeetingNotes ?? "";
                          const base = { userNotes: nextUser, postMeetingNotes: nextPost };
                          notesDraftRevRef.current += 1;
                          setActiveNotesBase(m.id, base);
                          setUserNotesDraft(nextUser);
                          setPostNotesDraft(nextPost);
                          setEditingNotes(true);
                          updateDraftEntry(m.id, m, {
                            editingNotes: true,
                            userNotesDraft: nextUser,
                            postNotesDraft: nextPost,
                            notesRev: notesDraftRevRef.current,
                            editingTitle,
                            titleDraft,
                            titleRev: titleDraftRevRef.current,
                          }, base);
                        }}
                      >
                        {m.userNotes || m.postMeetingNotes ? "Edit notes" : "Add notes"}
                      </button>
                    )}
                  </div>
                  {editingNotes ? (
                    <div className="tpl-editor">
                      {notesDraftConflict && (
                        <NotesDraftConflictBanner
                          onMerge={() => {
                            notesDraftRevRef.current += 1;
                            const merged = rebaseNotesDraftOnLatest(id, m, {
                              editingNotes: true,
                              userNotesDraft,
                              postNotesDraft,
                              notesRev: notesDraftRevRef.current,
                              editingTitle,
                              titleDraft,
                              titleRev: titleDraftRevRef.current,
                            });
                            setUserNotesDraft(merged.userNotesDraft);
                            setPostNotesDraft(merged.postNotesDraft);
                            setError(null);
                          }}
                        />
                      )}
                      <label className="field">
                        <span className="field-l">Meeting notes</span>
                        <textarea
                          className="md-notes-edit"
                          disabled={busyAction}
                          value={userNotesDraft}
                          onChange={(e) => {
                            const val = e.target.value;
                            notesDraftRevRef.current += 1;
                            setUserNotesDraft(val);
                            updateDraftEntry(id, m, {
                              editingNotes: true,
                              userNotesDraft: val,
                              postNotesDraft,
                              notesRev: notesDraftRevRef.current,
                              editingTitle,
                              titleDraft,
                              titleRev: titleDraftRevRef.current,
                            });
                          }}
                          placeholder="Notes captured during the meeting…"
                        />
                      </label>
                      <label className="field">
                        <span className="field-l">Post-meeting notes</span>
                        <textarea
                          className="md-notes-edit"
                          disabled={busyAction}
                          value={postNotesDraft}
                          onChange={(e) => {
                            const val = e.target.value;
                            notesDraftRevRef.current += 1;
                            setPostNotesDraft(val);
                            updateDraftEntry(id, m, {
                              editingNotes: true,
                              userNotesDraft,
                              postNotesDraft: val,
                              notesRev: notesDraftRevRef.current,
                              editingTitle,
                              titleDraft,
                              titleRev: titleDraftRevRef.current,
                            });
                          }}
                          placeholder="Follow-up thoughts, decisions, context…"
                        />
                      </label>
                      <div className="md-notes-acts">
                        <button type="button" className="btn p sm" disabled={busyAction || notesDraftConflict} onClick={() => void saveNotes()}>
                          {busyAction ? "Saving…" : "Save notes"}
                        </button>
                        <button
                          type="button"
                          className="btn g sm"
                          disabled={busyAction}
                          onClick={() => {
                            notesDraftRevRef.current += 1;
                            setEditingNotes(false);
                            clearActiveNotesBase(id);
                            updateDraftEntry(id, m, {
                              editingNotes: false,
                              userNotesDraft: "",
                              postNotesDraft: "",
                              notesRev: notesDraftRevRef.current,
                              editingTitle,
                              titleDraft,
                              titleRev: titleDraftRevRef.current,
                            });
                          }}
                        >
                          Cancel
                        </button>
                      </div>
                    </div>
                  ) : (
                    <>
                      {m.userNotes && <Markdown text={m.userNotes} onStamp={turns.length ? showAt : undefined} />}
                      {m.postMeetingNotes && <Markdown text={m.postMeetingNotes} onStamp={turns.length ? showAt : undefined} />}
                      {!m.userNotes && !m.postMeetingNotes && (
                        <small className="ins-stat-sub">No personal notes yet.</small>
                      )}
                    </>
                  )}
                </section>
                )}
                {m.bookmarks.length > 0 && (
                  <section className="md-sec">
                    <h2 className="md-h">Bookmarks</h2>
                    <ul className="md-marks">
                      {m.bookmarks.map((b, i) => <li key={i}>{turns.length ? <button className="md-ts md-stamp" type="button" onClick={() => showAt(b.seconds)} data-tip="Show in the transcript" aria-label={`${stamp(b.seconds)}, show in transcript`}>{stamp(b.seconds)}</button> : <span className="md-ts md-stamp">{stamp(b.seconds)}</span>}{b.label}</li>)}
                    </ul>
                  </section>
                )}
              </Tabs.Panel>

              <Tabs.Panel value="transcript" className="md-panel">
                {speakerRoster.length > 0 && (
                  <div className="md-spks" ref={spksRef} aria-label="Speakers">
                    <span className="md-spks-lbl">Speakers</span>
                    {speakerRoster.map((sp) => {
                      const isRenaming = renamingSpeaker?.key === sp.key;
                      const isOpen = isRenaming || hoveredSpeaker === sp.key || pinnedSpeaker === sp.key;
                      const cardName = sp.displayName ?? sp.label;
                      const suggestedName = sp.displayName ?? sp.label;
                      const personKey = sp.email?.toLowerCase() ?? (sp.displayName ? sp.displayName.toLowerCase() : null);
                      const statusLine = sp.state === "confirmed"
                        ? (sp.voiceKnown ? "Voice remembered" : "Confirmed")
                        : sp.state === "suggested"
                          ? (sp.confidence != null
                              ? `Voice match · ${Math.round(sp.confidence * 100)}%`
                              : sp.reason
                                ? `From ${sp.reason.toLowerCase()}`
                                : "Suggested match")
                          : "Unidentified speaker";
                      return (
                        <div
                          key={sp.key}
                          className="md-spk-wrap"
                          onMouseEnter={() => setHoveredSpeaker(sp.key)}
                          onMouseLeave={() => setHoveredSpeaker((cur) => (cur === sp.key ? null : cur))}
                        >
                          <button
                            type="button"
                            className={"md-spk-chip is-" + sp.state}
                            aria-expanded={isOpen}
                            onClick={() => {
                              setPinnedSpeaker((cur) => (cur === sp.key ? null : sp.key));
                              setRenamingSpeaker(null);
                            }}
                          >
                            <span>{sp.state === "suggested" ? `${cardName}?` : cardName}</span>
                            {sp.state === "confirmed" && <Icons.check />}
                          </button>

                          {isOpen && (
                            <div className="md-spk-pop">
                              <div className="md-spk-card" role="dialog" aria-label={`Speaker ${cardName}`}>
                                <div className="md-spk-card-head">
                                  <PersonFace className="face md-spk-face" name={cardName} email={sp.email} seed={personKey} letters={2} />
                                  <div className="md-spk-card-meta">
                                    <strong>{cardName}</strong>
                                    {sp.email && <small className="md-spk-email">{sp.email}</small>}
                                    <span className="md-spk-status">{statusLine}</span>
                                  </div>
                                </div>

                                {isRenaming ? (
                                  <form
                                    className="md-spk-form"
                                    onSubmit={(e) => { e.preventDefault(); void submitSpeakerRename(); }}
                                  >
                                    <input
                                      className="ai-input"
                                      autoFocus
                                      value={speakerDraft}
                                      onChange={(e) => setSpeakerDraft(e.target.value)}
                                      placeholder="Speaker name"
                                      aria-label={`Rename ${sp.label}`}
                                    />
                                    {m.voiceIdEnabled !== false && (
                                      <small className="md-spk-hint">Resonant will remember this voice</small>
                                    )}
                                    <div className="md-spk-form-acts">
                                      <button type="submit" className="btn p sm" disabled={busyAction}>Save</button>
                                      <button type="button" className="btn g sm" onClick={() => setRenamingSpeaker(null)}>Cancel</button>
                                    </div>
                                  </form>
                                ) : sp.state === "suggested" ? (
                                  <div className="md-spk-acts">
                                    <button
                                      type="button"
                                      className="btn p sm"
                                      disabled={busyAction}
                                      onClick={() => void confirmSpeaker(sp.key, suggestedName)}
                                    >
                                      <Icons.check />
                                      Confirm
                                    </button>
                                    <button
                                      type="button"
                                      className="btn g sm"
                                      onClick={() => {
                                        setPinnedSpeaker(sp.key);
                                        setRenamingSpeaker({ key: sp.key, label: sp.label });
                                        setSpeakerDraft(suggestedName);
                                      }}
                                    >
                                      Rename…
                                    </button>
                                  </div>
                                ) : sp.state === "confirmed" ? (
                                  <div className="md-spk-acts">
                                    {personKey && (
                                      <button
                                        type="button"
                                        className="btn g sm"
                                        onClick={() => {
                                          setPinnedSpeaker(null);
                                          setHoveredSpeaker(null);
                                          onOpenPerson(personKey);
                                        }}
                                      >
                                        View profile
                                      </button>
                                    )}
                                    <button
                                      type="button"
                                      className="btn g sm"
                                      onClick={() => {
                                        setPinnedSpeaker(sp.key);
                                        setRenamingSpeaker({ key: sp.key, label: sp.label });
                                        setSpeakerDraft(cardName);
                                      }}
                                    >
                                      Rename…
                                    </button>
                                  </div>
                                ) : (
                                  <>
                                    {unmatchedPeople.length > 0 && (
                                      <div className="md-spk-picks">
                                        {unmatchedPeople.map((p, idx) => {
                                          const candidateLabel = p.name ?? p.email!;
                                          return (
                                            <button
                                              key={p.email ?? candidateLabel ?? idx}
                                              type="button"
                                              className="md-spk-pick"
                                              disabled={busyAction}
                                              onClick={() => void confirmSpeaker(sp.key, candidateLabel)}
                                            >
                                              {candidateLabel}
                                            </button>
                                          );
                                        })}
                                      </div>
                                    )}
                                    <div className="md-spk-acts">
                                      <button
                                        type="button"
                                        className="btn g sm"
                                        onClick={() => {
                                          setPinnedSpeaker(sp.key);
                                          setRenamingSpeaker({ key: sp.key, label: sp.label });
                                          setSpeakerDraft("");
                                        }}
                                      >
                                        Rename…
                                      </button>
                                    </div>
                                  </>
                                )}
                              </div>
                            </div>
                          )}
                        </div>
                      );
                    })}
                    {onOpenSettings && (
                      <button
                        type="button"
                        className="md-vid-btn"
                        data-tip="Manage voice recognition in Settings"
                        onClick={onOpenSettings}
                      >
                        {m.voiceIdEnabled !== false ? "Voice ID on" : "Voice ID off"}
                      </button>
                    )}
                  </div>
                )}
                {!m.transcript && <div className="empty">No transcript was saved for this meeting.</div>}
                {m.transcript && shownTurns.length === 0 && <div className="empty">Nothing in the transcript matches “{query}”.</div>}
                <ol className="md-turns">
                  {shownTurns.map((t, i) => {
                    const same = !q && i > 0 && shownTurns[i - 1]!.speaker === t.speaker;
                    const resolvedKey = t.speakerKey
                      ?? speakerChipKeyByLabel.get(t.speaker)
                      ?? null;
                    const spItem = resolvedKey ? speakerByKey.get(resolvedKey) : undefined;
                    const turnScenes = scenesBeforeTurn.get(i);
                    return (
                      <Fragment key={i}>
                        {turnScenes && turnScenes.length > 0 && (
                          <li className="md-turn-screen">
                            {turnScenes.map((sc) => (
                              <button
                                key={sc.id}
                                type="button"
                                className="md-turn-screen-btn"
                                onClick={() => {
                                  setScreenUi((prev) => ({ ...prev, focusedSceneId: sc.id }));
                                  setTab("screens");
                                }}
                                data-tip="Inspect captured screen in Screens tab"
                              >
                                <Icons.eye />
                                <span className="md-turn-screen-ts">{stamp(sc.startedAtSeconds)}</span>
                                <span className="md-turn-screen-kind">{sc.kind}</span>
                                <span className="md-turn-screen-title">{sc.title}</span>
                              </button>
                            ))}
                          </li>
                        )}
                        <li
                          tabIndex={0}
                        data-turn={i}
                        data-ctx="turn"
                        data-ctx-id={`${m.id}:${i}`}
                        data-turn-text={t.text}
                        data-turn-time={t.time ?? ""}
                        data-turn-speaker={t.speaker}
                        className={"md-turn" + (t.speaker === "You" || t.speaker === "Me" ? " me" : "") + (same ? " cont" : "") + (flash === i && !q ? " flash" : "")}
                        data-speaker={(speakerIndexByName.get(t.speaker) ?? -1) % 6}
                      >
                        <span className="md-ts">{t.time}</span>
                        {!same && t.speaker && spItem ? (
                          <button
                            type="button"
                            className={"md-who" + (spItem.state === "suggested" ? " is-suggested" : "")}
                            onClick={() => {
                              setPinnedSpeaker(spItem.key);
                              setRenamingSpeaker(null);
                              scroller.current?.scrollTo?.({ top: 0, behavior: reducedMotion() ? "auto" : "smooth" });
                            }}
                          >
                            {t.speaker}
                          </button>
                        ) : (
                          <b className="md-who">{same ? "" : t.speaker}</b>
                        )}
                        <p>{q ? highlight(t.text, q) : t.text}</p>
                        </li>
                      </Fragment>
                    );
                  })}
                </ol>
              </Tabs.Panel>

              <Tabs.Panel value="screens" className="md-panel">
                <MeetingScreenTimeline
                  meetingId={m.id}
                  scenes={screenScenes}
                  turns={correlatedTurns}
                  focusedSceneId={screenUi.focusedSceneId}
                  onJumpToTranscript={(sec) => showAt(sec)}
                  onCaptureNow={isLiveRecording && meetings?.captureScreenNow ? () => void handleCaptureScreenNow() : undefined}
                  canCaptureNow={isLiveRecording && !live?.paused}
                  capturing={screenUi.capturing}
                />
              </Tabs.Panel>
            </Tabs.Root>
          )}
        </div>
      </div>

      {hasDock && m && (
        <div className="md-float-dock">
          <MeetingAsk
            key={m.id}
            id={m.id}
            recipes={askRecipes}
            onRecipesChange={setAskRecipes}
            onOpenAISettings={onOpenAISettings}
            copied={copied}
            onCopy={copy}
            onCite={showAt}
          />
        </div>
      )}
    </section>
  );
}

function safeHost(url: string): string | null {
  try { return new URL(url).host; } catch { return null; }
}

// ── ask about this meeting (minified floating pill) ──────────────────────

/** One-tap asks for a saved meeting (matching WebUIBridge.askRecipes in Swift). */
const ASK_RECIPES: AskRecipe[] = [
  { id: "whatDidIMiss", title: "Quick Recap", isBuiltIn: true },
  { id: "summarizeKeyDecisions", title: "Key Decisions", isBuiltIn: true },
  { id: "extractActionItems", title: "Action Items", isBuiltIn: true },
  { id: "objectionsAndRisks", title: "Risks & Blockers", isBuiltIn: true },
];

type AskRequest = { params: { question?: string; recipe?: string }; label: string };

/** Grounded Q&A over this meeting's transcript and notes, inside a slim 40px
 *  floating pill whose reply drawer unfolds on hover/click of the reply chip
 *  or focus in the follow-up field. */
function MeetingAsk({
  id,
  recipes,
  onRecipesChange,
  onOpenAISettings,
  onCite,
  onCopy,
  copied,
}: {
  id: string;
  recipes: AskRecipe[];
  onRecipesChange: (next: AskRecipe[]) => void;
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
  const [pinnedOpen, setPinnedOpen] = useState(false);
  const [hoverOpen, setHoverOpen] = useState(false);
  const [focusOpen, setFocusOpen] = useState(false);
  const [promptsOpen, setPromptsOpen] = useState(false);
  const [templatesOpen, setTemplatesOpen] = useState(false);
  const seq = useRef(0);
  const last = useRef<AskRequest | null>(null);
  const pillRef = useRef<HTMLElement>(null);
  const input = useRef<HTMLInputElement>(null);
  const thread = useRef<HTMLDivElement>(null);
  const uid = useId();
  const threadId = `${uid}-thread`, hintId = `${uid}-hint`, headId = `${uid}-h`;

  const collapse = useCallback(() => {
    setPinnedOpen(false);
    setHoverOpen(false);
    setFocusOpen(false);
  }, []);

  // Another meeting: invalidate in-flight Ask requests and start fresh.
  useEffect(() => {
    seq.current += 1;
    last.current = null;
    setAnswers([]);
    setQ("");
    setError(null);
    setPending(null);
    setEmpty(false);
    setPinnedOpen(false);
    setHoverOpen(false);
    setFocusOpen(false);
    setPromptsOpen(false);
    setTemplatesOpen(false);
    return () => { seq.current += 1; };
  }, [id]);

  const active = answers.length > 0 || pending !== null || error !== null;
  const drawerOpen = active && (pinnedOpen || hoverOpen || focusOpen);

  useEffect(() => {
    const onAskMoment = (ev: Event) => {
      const detail = (ev as CustomEvent<{ meetingId?: string; speaker?: string; time?: string; text?: string }>).detail;
      if (!detail || (detail.meetingId && detail.meetingId !== id)) return;
      const snippet = detail.text ? `"${detail.text.slice(0, 120)}"` : "";
      const who = detail.speaker ? `${detail.speaker}${detail.time ? ` (${detail.time})` : ""}: ` : "";
      setQ(`About ${who}${snippet} — `);
      setPromptsOpen(false);
      setTemplatesOpen(false);
      setPinnedOpen(true);
      requestAnimationFrame(() => input.current?.focus());
    };
    const onFocusAsk = () => {
      setPinnedOpen(true);
      requestAnimationFrame(() => input.current?.focus());
    };
    window.addEventListener("resonant:ask-moment", onAskMoment);
    window.addEventListener("resonant:focus-ask", onFocusAsk);
    return () => {
      window.removeEventListener("resonant:ask-moment", onAskMoment);
      window.removeEventListener("resonant:focus-ask", onFocusAsk);
    };
  }, [id]);

  useEffect(() => {
    if (!drawerOpen && !promptsOpen && !templatesOpen) return;
    const onDown = (e: PointerEvent) => {
      if (pillRef.current && !pillRef.current.contains(e.target as Node)) {
        collapse();
        setPromptsOpen(false);
        setTemplatesOpen(false);
      }
    };
    document.addEventListener("pointerdown", onDown);
    return () => document.removeEventListener("pointerdown", onDown);
  }, [drawerOpen, promptsOpen, templatesOpen, collapse]);

  // Keep the newest exchange in view when the reply drawer unfolds.
  useEffect(() => {
    const el = thread.current;
    if (!el || !drawerOpen) return;
    const newest = el.lastElementChild as HTMLElement | null;
    const top = newest ? Math.min(newest.offsetTop - 12, el.scrollHeight - el.clientHeight) : el.scrollHeight;
    el.scrollTo?.({ top, behavior: reducedMotion() ? "auto" : "smooth" });
  }, [answers.length, pending, error, drawerOpen]);

  const ask = async (req: AskRequest) => {
    const n = ++seq.current;
    last.current = req;
    setPending(req.label); setError(null); setEmpty(false);
    setPromptsOpen(false); setTemplatesOpen(false); setPinnedOpen(true);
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
    setAnswers([]); setPending(null); setError(null); setEmpty(false);
    collapse();
    input.current?.focus();
  };

  const count = answers.length;
  const countLabel = `${count} ${replies.select(count) === "one" ? "reply" : "replies"}`;
  const status = pending
    ? "Reading the transcript…"
    : error && count === 0
      ? "Couldn’t answer"
      : countLabel;
  const newest = answers[answers.length - 1];

  return (
    <section
      ref={pillRef}
      className={"md-float-pill" + (drawerOpen ? " open" : "")}
      aria-labelledby={headId}
      onMouseLeave={() => setHoverOpen(false)}
      onBlur={(e) => {
        const next = e.relatedTarget as Node | null;
        if (next && pillRef.current?.contains(next)) return;
        setFocusOpen(false);
      }}
      onKeyDown={(e) => {
        if (e.key !== "Escape" || e.defaultPrevented) return;
        if (templatesOpen) {
          e.stopPropagation();
          setTemplatesOpen(false);
        } else if (promptsOpen) {
          e.stopPropagation();
          setPromptsOpen(false);
        } else if (drawerOpen) {
          e.stopPropagation();
          collapse();
        }
      }}
    >
      <h2 className="sr-only" id={headId}>Ask about this meeting</h2>
      <p className="sr-only" role="status">{pending ? `Asking: ${pending}. Reading the transcript…` : error ? "" : newest ? `Answer ready: ${newest.question}` : ""}</p>

      {promptsOpen && !templatesOpen && (
        <div className="md-prompts-pop" role="menu" aria-label="Quick prompts">
          {recipes.map((r) => (
            <button
              key={r.id}
              type="button"
              role="menuitem"
              className="md-prompts-item"
              onClick={() => {
                setPromptsOpen(false);
                void ask({ params: { recipe: r.id }, label: r.title });
              }}
            >
              <span>{r.title}</span>
            </button>
          ))}
          <div className="msep" />
          <button
            type="button"
            role="menuitem"
            className="md-prompts-item"
            onClick={() => {
              setPromptsOpen(false);
              setTemplatesOpen(true);
            }}
          >
            <Icons.pen />
            <span>Manage prompts…</span>
          </button>
        </div>
      )}

      {templatesOpen && (
        <div className="md-prompts-sheet" role="dialog" aria-label="Manage prompts">
          <div className="md-prompts-sheet-h">
            <span className="eyebrow">Prompts</span>
            <button type="button" className="btn g sm" onClick={() => setTemplatesOpen(false)}>Done</button>
          </div>
          <AskTemplatesManager
            recipes={recipes}
            onRecipesChange={onRecipesChange}
            onRunRecipe={(r) => {
              setTemplatesOpen(false);
              input.current?.focus();
              void ask({ params: { recipe: r.id }, label: r.title });
            }}
          />
        </div>
      )}

      {drawerOpen && (
        <>
          <div className="md-thread-head">
            <span className="md-thread-status">{status}</span>
            <AIStatusPill compact task="meetings" onOpenSettings={onOpenAISettings} className="md-eng" />
            {(count > 0 || error !== null) && (
              <button type="button" className="md-thread-btn" onClick={clear}>Clear</button>
            )}
            <button
              type="button"
              className="md-ia md-thread-close"
              aria-label="Hide replies"
              data-tip="Hide replies"
              onClick={collapse}
            >
              <Icons.chevDown />
            </button>
          </div>

          <div className="md-chat-thread" id={threadId} ref={thread} tabIndex={0} role="region" aria-label="Answers">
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
                          <button type="button" className="md-ts md-stamp" onClick={() => onCite(c.seconds)} aria-label={`${stamp(c.seconds)}, show in transcript`}>{stamp(c.seconds)}</button>
                          <b>{c.speaker}</b>
                          <q>{c.excerpt}</q>
                        </li>
                      ))}
                    </ol>
                  </div>
                )}
                <footer className="md-ans-f">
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
        </>
      )}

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
        {active && (
          <button
            type="button"
            className="md-pill-replies"
            aria-expanded={drawerOpen}
            aria-controls={threadId}
            onMouseEnter={() => { if (active) setHoverOpen(true); }}
            onClick={() => {
              if (pinnedOpen || focusOpen) collapse();
              else setPinnedOpen(true);
            }}
          >
            {pending ? <><span className="md-ans-dot" aria-hidden="true" /><span>Thinking…</span></>
              : error && count === 0 ? <span>Error</span>
              : <span>{countLabel}</span>}
            <Icons.chevDown />
          </button>
        )}
        <input
          ref={input}
          value={q}
          name="question"
          onFocus={() => { if (active) setFocusOpen(true); }}
          onChange={(e) => {
            const val = e.target.value;
            if (val === "/" && q === "") {
              setPromptsOpen(true);
              setTemplatesOpen(false);
              setQ("");
              return;
            }
            setQ(val);
            if (empty) setEmpty(false);
          }}
          onKeyDown={(e) => {
            if (e.key !== "Escape") return;
            if (q) { e.preventDefault(); e.stopPropagation(); setQ(""); setEmpty(false); }
            else if (drawerOpen) { e.preventDefault(); e.stopPropagation(); collapse(); }
          }}
          placeholder={active ? "Ask a follow-up…" : "Ask about this meeting…"}
          aria-label="Ask about this meeting"
          aria-invalid={empty || undefined}
          aria-describedby={empty ? hintId : undefined}
          autoComplete="off"
        />
        <button
          type="button"
          className={"md-ia md-pill-slash" + (promptsOpen || templatesOpen ? " active" : "")}
          aria-label="Prompts"
          aria-expanded={promptsOpen || templatesOpen}
          data-tip="Prompts (/)"
          onClick={() => {
            if (templatesOpen) { setTemplatesOpen(false); setPromptsOpen(false); }
            else setPromptsOpen((v) => !v);
          }}
        >
          <Icons.slash />
        </button>
        <button className="md-send" type="submit" disabled={pending !== null} aria-label="Ask">
          <Icons.arrowUp />
        </button>
      </form>
      {empty && <p className="md-float-hint" id={hintId}>{active ? "Type a follow-up first." : "Type a question, or pick a prompt."}</p>}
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
