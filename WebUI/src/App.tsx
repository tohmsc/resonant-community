import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Tabs } from "@base-ui/react/tabs";
import { Tooltip } from "@base-ui/react/tooltip";
import { Menu } from "@base-ui/react/menu";
import { ImportDialog } from "./components/Import";
import { isSettingsPage, SETTINGS_PAGES, SettingsScreen, type SettingsPage } from "./screens/Settings";
import { VaultScreen } from "./screens/Vault";
import { VocabularyScreen } from "./screens/Vocabulary";
import { AIAppsScreen } from "./screens/AIApps";
import { AIProcessingScreen } from "./screens/AIProcessing";
import { call, onPush, type FeedItem, type FeedKind, type FolderSummary, type HomeSnapshot, type LegacyTab, type MCPStatus } from "./bridge";
import { Icons } from "./components/Icons";
import { BrandMark } from "./components/AppLogo";
import { MeetingController } from "./components/MeetingController";
import { DictationStatus } from "./components/DictationStatus";
import { TriggerKeyItem } from "./components/TriggerKeyItem";
import { MeetingPanel } from "./components/MeetingPanel";
import { useMeetings } from "./meetings";
import { CommandPalette, type Command } from "./components/CommandPalette";
import { CompanyMark, DeleteFolderDialog, DeleteItemDialog, Faces, FolderNameDialog, ITEM_MIME, ItemMenu, SidebarLibrary, SuggestionChip, TagDialog, type AppSummary, type Scope } from "./components/Organize";
import { displayName } from "./brands";
import { MeetingDetailScreen } from "./screens/MeetingDetail";
import { emailDomain, PersonFace } from "./components/PersonFace";
import "./organize.css";

type Filter = "all" | FeedKind;
// Vocabulary and AI apps (MCP) are Settings pages; see SETTINGS_PAGES.
type View = "feed" | "vault" | "settings" | "meeting";

const KIND_LABEL: Record<FeedKind, string> = { dictation: "Dictation", meeting: "Meeting", memo: "Memo" };

// ── formatting ────────────────────────────────────────────────────────────

const time = (iso: string) => new Date(iso).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", hour12: false });

/** "#hire" → "hire": a search for tags only. null when the query isn't a tag search. */
const tagQuery = (q: string): string | null => (q.trim().startsWith("#") ? q.trim().replace(/^#+/, "").toLowerCase() : null);

function dayLabel(iso: string): string {
  const d = new Date(iso);
  const start = (x: Date) => new Date(x.getFullYear(), x.getMonth(), x.getDate()).getTime();
  const diff = Math.round((start(new Date()) - start(d)) / 86_400_000);
  if (diff === 0) return "Today";
  if (diff === 1) return "Yesterday";
  return d.toLocaleDateString([], diff < 7 ? { weekday: "long" } : { weekday: "short", day: "numeric", month: "short" });
}

function duration(s: number | null): string {
  if (!s || s <= 0) return "";
  if (s < 60) return `0:${String(s).padStart(2, "0")}`;
  const m = Math.floor(s / 60);
  if (m < 60) return s < 600 ? `${m}:${String(s % 60).padStart(2, "0")}` : `${m}m`;
  const h = Math.floor(m / 60);
  return m % 60 ? `${h}h ${m % 60}m` : `${h}h`;
}

function greeting(): string {
  const h = new Date().getHours();
  return h < 5 ? "Good evening" : h < 12 ? "Good morning" : h < 18 ? "Good afternoon" : "Good evening";
}

function subtitle(it: FeedItem): string {
  const parts: string[] = [KIND_LABEL[it.kind]];
  if (it.kind === "dictation" && it.wordCount) parts.push(it.wordCount === 1 ? "1 word" : `${it.wordCount} words`);
  if (it.kind !== "dictation" && it.wordCount) parts.push(`${it.wordCount.toLocaleString()} words`);
  return parts.join(" · ");
}

// ── pieces ────────────────────────────────────────────────────────────────

function Row({ it, open, onToggle, folders, onNewFolder, onEditTags, onDelete, onAutoTagged, dismissed, onDismiss }: {
  it: FeedItem; open: boolean; onToggle: () => void; folders: FolderSummary[];
  onNewFolder: (it: FeedItem) => void; onEditTags: (it: FeedItem) => void;
  onDelete: (it: FeedItem) => void; onAutoTagged: () => void;
  dismissed: boolean; onDismiss: () => void;
}) {
  const isMeeting = it.kind === "meeting";
  const Icon = Icons[it.kind];
  const title = it.kind === "dictation" ? it.text : it.title || it.text;
  const source = { bundleId: it.bundleId, url: it.url, appName: it.appName };
  const where = displayName(source);
  const tags = it.tags ?? [];
  const folderNames = (it.folderIds ?? []).map((id) => folders.find((f) => f.id === id)?.name).filter(Boolean) as string[];
  const suggestion = !dismissed && !folderNames.length ? it.suggestions?.[0] : undefined;

  const [copied, setCopied] = useState(false);
  const [autoTagged, setAutoTagged] = useState(false);
  const [autoTagging, setAutoTagging] = useState(false);

  useEffect(() => {
    if (!copied) return;
    const id = setTimeout(() => setCopied(false), 1400);
    return () => clearTimeout(id);
  }, [copied]);

  useEffect(() => {
    if (!autoTagged) return;
    const id = setTimeout(() => setAutoTagged(false), 1400);
    return () => clearTimeout(id);
  }, [autoTagged]);

  // Meetings only: a dictation is already tied to the app it went to.
  const autoTag = async () => {
    if (!isMeeting || autoTagging) return;
    setAutoTagging(true);
    try {
      const res = await call("org.autoTag", { itemId: it.id });
      if (res?.ok) { setAutoTagged(true); onAutoTagged(); }
    } finally {
      setAutoTagging(false);
    }
  };

  return (
    <div className={"row" + (open ? " open" : "")} data-item-id={it.id} draggable={it.kind === "meeting"}
      onDragStart={it.kind === "meeting" ? (e) => { e.dataTransfer.setData(ITEM_MIME, it.id); e.dataTransfer.setData("text/plain", title); e.dataTransfer.effectAllowed = "move"; } : undefined}>
      <button className="row-hit" onClick={onToggle} aria-expanded={it.kind === "meeting" ? undefined : open}>
        <span className="t">{time(it.date)}</span>
        <span className="k">{where ? <BrandMark source={source} fallback={<Icon />} /> : <Icon />}</span>
        <span className="w">
          <span className="ttl">{title}</span>
          {/* one meta line: kind · size · folders · tags */}
          <span className="sub" data-time={time(it.date)}>
            {subtitle(it)}
            {folderNames.map((n) => <span key={n} className="sub-folder"><Icons.folder />{n}</span>)}
            {tags.length > 0 && <span className="sub-tags">{tags.map((t) => `#${t}`).join(" ")}</span>}
          </span>
        </span>
        <span className="row-right">
          {(it.people?.length ?? 0) > 0 && <Faces people={it.people!} />}
          {it.kind !== "dictation" && <span className="n">{duration(it.durationSeconds)}</span>}
        </span>
      </button>
      {open && suggestion && (
        <div className="row-meta">
          <SuggestionChip item={it} onDismiss={onDismiss} />
          <span className="why">{suggestion.reason}</span>
        </div>
      )}
      {/* Fixed rail: same buttons in the same places on every row. The meeting-only
          tag button sits first so copy, delete and ⋯ keep one x down the list.
          Folder suggestions live in ⋯, not here, so the rail never changes width. */}
      <span className="row-acts">
        {isMeeting && (
          <Tooltip.Root>
            <Tooltip.Trigger
              render={
                <button
                  className="row-act"
                  disabled={autoTagging}
                  aria-label={autoTagged ? "Auto-tagged" : "Tags"}
                  onClick={(e) => { e.stopPropagation(); onEditTags(it); }}
                  onContextMenu={(e) => { e.preventDefault(); e.stopPropagation(); autoTag(); }}
                >
                  {autoTagged ? <Icons.check /> : <Icons.tag />}
                </button>
              }
            />
            <Tooltip.Portal>
              <Tooltip.Positioner side="top" align="center" sideOffset={6}>
                <Tooltip.Popup className="tip">{autoTagged ? "Auto-tagged" : "Tags · right-click to auto-tag"}</Tooltip.Popup>
              </Tooltip.Positioner>
            </Tooltip.Portal>
          </Tooltip.Root>
        )}
        <button
          className="row-act"
          aria-label={copied ? "Copied" : "Copy text"}
          title={copied ? "Copied" : "Copy"}
          onClick={async (e) => {
            e.stopPropagation();
            try {
              const res = await call("item.copy", { id: it.id });
              if (res?.ok) setCopied(true);
            } catch {
              // ignore clipboard write failure
            }
          }}
        >
          {copied ? <Icons.check /> : <Icons.copy />}
        </button>
        <button
          className="row-act danger"
          aria-label={`Delete ${KIND_LABEL[it.kind].toLowerCase()}`}
          title="Delete"
          onClick={(e) => { e.stopPropagation(); onDelete(it); }}
        >
          <Icons.trash />
        </button>
        <ItemMenu item={it} folders={folders} onNewFolder={() => onNewFolder(it)} onEditTags={() => onEditTags(it)} onAutoTag={isMeeting ? autoTag : undefined} />
      </span>
      {open && it.text && it.kind !== "dictation" && <p className="row-body">{it.text}</p>}
    </div>
  );
}

const pluralRules = new Intl.PluralRules();
const itemCount = (n: number) => `${n} ${pluralRules.select(n) === "one" ? "item" : "items"}`;

// ── layout ────────────────────────────────────────────────────────────────

/** Breakpoints, from content needs rather than devices:
 *  - sidebar inline from 900px (below that, content would drop under ~560px)
 *  - meeting panel inline from 1180px (224 sidebar + 560 content + 340 panel + gutters)
 *  Rows adapt to the list's own width with container queries (styles.css). */
export const BP = { sidebar: 900, panel: 1180 };

function useMinWidth(px: number): boolean {
  const q = `(min-width: ${px}px)`;
  const [match, setMatch] = useState(() => matchMedia(q).matches);
  useEffect(() => {
    const m = matchMedia(q);
    const on = () => setMatch(m.matches);
    m.addEventListener("change", on);
    return () => m.removeEventListener("change", on);
  }, [q]);
  return match;
}

/** A button whose name shows as a tooltip (the button keeps it as its aria-label). */
function IconTip({ label, side = "top", children }: { label: string; side?: "top" | "bottom"; children: React.ReactElement }) {
  return (
    <Tooltip.Root>
      <Tooltip.Trigger render={children} />
      <Tooltip.Portal>
        <Tooltip.Positioner side={side} align="center" sideOffset={6}>
          <Tooltip.Popup className="tip">{label}</Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}

/** One icon in the sidebar's bottom strip. */
function SideTool({ label, current, onClick, children }: { label: string; current?: boolean; onClick: () => void; children: React.ReactNode }) {
  return (
    <IconTip label={label}>
      <button type="button" className="side-tool" aria-label={label} aria-current={current ? "page" : undefined} onClick={onClick}>
        {children}
      </button>
    </IconTip>
  );
}

/** The Settings page behind the gear on each kind's tab. */
const FILTER_SETTINGS: Record<FeedKind, { label: string; page: SettingsPage }> = {
  dictation: { label: "Dictation settings", page: "dictation" },
  meeting: { label: "Meeting settings", page: "meetings" },
  memo: { label: "Memo settings", page: "memos" },
};

// ── app ───────────────────────────────────────────────────────────────────

export function App() {
  const [snap, setSnap] = useState<HomeSnapshot | null>(null);
  const [filter, setFilter] = useState<Filter>("all");
  const [view, setView] = useState<View>(() => {
    const p = new URLSearchParams(location.search);
    if (p.has("settings") || p.has("vocabulary") || p.has("mcp")) return "settings";
    if (p.has("vault")) return "vault";
    if (p.get("meeting")) return "meeting";
    return "feed";
  });
  // ?settings=dictation opens that page; ?vocabulary and ?mcp are Settings pages.
  const [settingsPage, setSettingsPage] = useState<SettingsPage>(() => {
    const p = new URLSearchParams(location.search);
    if (p.has("vocabulary")) return "vocabulary";
    if (p.has("mcp")) return "mcp";
    const page = p.get("settings");
    return isSettingsPage(page) ? page : "general";
  });
  const [scope, setScopeState] = useState<Scope>(() => {
    const p = new URLSearchParams(location.search);
    if (p.get("folder")) return { type: "folder", id: p.get("folder")! };
    if (p.get("app")) return { type: "app", key: p.get("app")!.toLowerCase() };
    if (p.get("person")) return { type: "person", key: p.get("person")! };
    if (p.get("company")) return { type: "company", domain: p.get("company")!.toLowerCase() };
    if (p.get("tag")) return { type: "tag", name: p.get("tag")! };
    return { type: "all" };
  });
  // Sidebar: inline when the window is wide enough unless you hid it; below
  // the breakpoint it becomes a drawer over the content.
  const wide = useMinWidth(BP.sidebar);
  const [sidebarHidden, setSidebarHidden] = useState(false);
  const [drawerOpen, setDrawerOpen] = useState(() => new URLSearchParams(location.search).has("drawer"));
  const sidebarInline = wide && !sidebarHidden;
  const toggleSidebar = () => { if (wide) setSidebarHidden((h) => !h); else setDrawerOpen((o) => !o); };
  useEffect(() => { if (wide) setDrawerOpen(false); }, [wide]);
  // The narrow-window drawer is modal: focus moves into it, the page behind is
  // inert, and closing returns focus to the button that opened it.
  const sideRef = useRef<HTMLElement>(null);
  const showSidebarRef = useRef<HTMLButtonElement>(null);
  const wasDrawerOpen = useRef(false);
  useEffect(() => {
    if (drawerOpen) sideRef.current?.querySelector<HTMLElement>(".search input, .side-back")?.focus();
    else if (wasDrawerOpen.current) showSidebarRef.current?.focus();
    wasDrawerOpen.current = drawerOpen;
  }, [drawerOpen]);
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      // ⌘\ and ⌃⌘S, the Mac's "Show/Hide Sidebar"
      if (e.metaKey && (e.key === "\\" || (e.ctrlKey && e.key.toLowerCase() === "s"))) { e.preventDefault(); toggleSidebar(); }
      // ⌘K: the command menu, from anywhere in the window (also closes it again).
      if (e.metaKey && !e.shiftKey && !e.altKey && !e.ctrlKey && e.key.toLowerCase() === "k") { e.preventDefault(); setCmdkOpen((o) => !o); }
      if (e.key === "Escape") {
        // Let open dialogs, menus, ⌘K, or components that handled Escape dismiss first.
        const overlay = document.querySelector("[role='dialog'], [role='alertdialog'], [role='menu'], [role='listbox']");
        if (e.defaultPrevented || overlay || cmdkOpen) return;
        if (drawerOpen) { setDrawerOpen(false); return; }
        // Esc leaves Settings for Home, unless it belongs to a form field.
        const t = e.target as HTMLElement | null;
        const editing = !!t?.closest?.("input, textarea, select, [contenteditable='true']");
        if (view === "settings" && !editing) goHome();
      }
    };
    addEventListener("keydown", onKey);
    return () => removeEventListener("keydown", onKey);
  });
  const setScope = (s: Scope) => { setView("feed"); setScopeState(s); setOpenId(null); setDrawerOpen(false); };
  // Settings takes over the sidebar. From the sidebar itself the drawer stays
  // open, so you see it switch and can pick a page; from anywhere else it closes.
  const openSettings = (page: SettingsPage = "general", { keepDrawer = false } = {}) => {
    setSettingsPage(page); setView("settings");
    if (!keepDrawer) setDrawerOpen(false);
    mainScroll.current?.scrollTo({ top: 0 });
  };
  const goHome = () => { setScope({ type: "all" }); setFilter("all"); setQuery(""); };
  // The sidebar's two modes. Going into Settings slides in from the right,
  // coming back from the left; the first render doesn't animate.
  const sideMode = view === "settings" ? "settings" : "home";
  const [prevSideMode, setPrevSideMode] = useState(sideMode);
  const [sideAnim, setSideAnim] = useState<"fwd" | "back" | null>(null);
  if (prevSideMode !== sideMode) { setPrevSideMode(sideMode); setSideAnim(sideMode === "settings" ? "fwd" : "back"); }
  const [newFolderFor, setNewFolderFor] = useState<FeedItem | "sidebar" | null>(null);
  const [renaming, setRenaming] = useState<FolderSummary | null>(null);
  const [tagging, setTagging] = useState<FeedItem | null>(null);
  const [deleting, setDeleting] = useState<FolderSummary | null>(null);
  const [deletingItem, setDeletingItem] = useState<FeedItem | null>(null);
  const [dismissedSugg, setDismissedSugg] = useState<Set<string>>(new Set());
  const [query, setQuery] = useState("");
  const [openId, setOpenId] = useState<string | null>(null);
  // The meeting page: clicking a meeting anywhere (Home, a folder, a person) opens it.
  const [meetingId, setMeetingId] = useState<string | null>(() => new URLSearchParams(location.search).get("meeting"));
  const mainScroll = useRef<HTMLDivElement>(null);
  const feedScroll = useRef(0);
  const openMeeting = (id: string) => {
    if (view === "feed") feedScroll.current = mainScroll.current?.scrollTop ?? 0;
    setMeetingId(id); setView("meeting"); setDrawerOpen(false);
    requestAnimationFrame(() => mainScroll.current?.scrollTo({ top: 0 }));
  };
  const closeMeeting = () => {
    setView("feed");
    // Back to where you were in the list.
    requestAnimationFrame(() => mainScroll.current?.scrollTo({ top: feedScroll.current }));
  };
  const [importOpen, setImportOpen] = useState(() => new URLSearchParams(location.search).has("import"));
  const openAIApps = () => openSettings("mcp");
  const openVault = () => { setView("vault"); setDrawerOpen(false); };
  const openInsights = () => { legacy("insights"); setDrawerOpen(false); };
  const [mcpStatus, setMcpStatus] = useState<MCPStatus | null>(null);
  const [recording, setRecording] = useState(false);
  const [cmdkOpen, setCmdkOpen] = useState(false);
  const [recordingSince, setRecordingSince] = useState<string | null>(null);
  const [audioSource, setAudioSource] = useState<"dictation" | "memo" | "meeting" | null>(null);
  const [activeMicName, setActiveMicName] = useState<string | null>(null);

  // Only the newest snapshot request may land: an older one finishing late
  // (a poll or push that started before a change) must not restore stale state.
  const loadSeq = useRef(0);
  const load = useCallback(() => {
    const seq = ++loadSeq.current;
    return call("home.snapshot").then((s) => {
      if (seq !== loadSeq.current) return;
      setSnap(s);
      setRecording(s.isRecording);
      setRecordingSince(s.recordingStartedAt);
      setAudioSource(s.activeAudioSource ?? null);
      setActiveMicName(s.activeMicName ?? null);
    });
  }, []);
  useEffect(() => {
    load().then(() => call("app.ready"));
    call("mcp.status")
      .then((s) => { if (s && typeof s.enabled === "boolean") setMcpStatus(s); })
      .catch(() => undefined);
    return onPush((e) => {
      if (e.name === "feed.changed") load();
      if (e.name === "recording.changed") {
        setRecording(e.payload.isRecording);
        setRecordingSince(e.payload.startedAt);
        if (e.payload.source !== undefined) setAudioSource(e.payload.source);
        if (e.payload.micName !== undefined) setActiveMicName(e.payload.micName);
      }
      if (e.name === "mcp.changed") setMcpStatus(e.payload);
    });
  }, [load]);

  const legacy = (tab: LegacyTab) => call("app.openLegacy", { tab });

  // Every delete is permanent, so dictations and memos confirm like meetings do.
  const handleDeleteItem = useCallback((it: FeedItem) => { setDeletingItem(it); }, []);

  // The meeting side panel opens on its own when a meeting is live or has
  // started, and stays closed for that meeting once you close it.
  const meetings = useMeetings();
  const live = meetings.data?.live;
  const liveOn = !!live && live.phase !== "saved" && live.phase !== "error";
  // One key per recording (its start, else its calendar occurrence, else the phase), never the title.
  const panelKey = liveOn ? `live:${live?.startedAt ?? live?.eventId ?? live?.phase}` : meetings.focusStatus === "now" && meetings.focus ? `ev:${meetings.focus.id}` : "";
  const [dismissedPanel, setDismissedPanel] = useState<string | null>(null);
  const [forcedPanel, setForcedPanel] = useState(() => new URLSearchParams(location.search).has("panel"));
  const panelOpen = forcedPanel || (!!panelKey && dismissedPanel !== panelKey);
  const togglePanel = () => {
    if (panelOpen) { setForcedPanel(false); setDismissedPanel(panelKey || "manual"); }
    else { setForcedPanel(true); setDismissedPanel(null); }
  };

  const apps = useMemo<AppSummary[]>(() => {
    const map = new Map<string, AppSummary>();
    for (const it of snap?.items ?? []) {
      const source = { bundleId: it.bundleId, url: it.url, appName: it.appName };
      const name = displayName(source);
      if (!name) continue;
      const key = name.toLowerCase();
      const prev = map.get(key);
      if (prev) prev.count += 1;
      else map.set(key, { key, name, count: 1, source });
    }
    return [...map.values()].sort((a, b) => b.count - a.count || a.name.localeCompare(b.name));
  }, [snap]);

  const groups = useMemo(() => {
    const q = query.trim().toLowerCase();
    const inScope = (i: FeedItem) =>
      scope.type === "all" ||
      (scope.type === "folder" && (i.folderIds ?? []).includes(scope.id)) ||
      (scope.type === "app" && (displayName({ bundleId: i.bundleId, url: i.url, appName: i.appName })?.toLowerCase() === scope.key)) ||
      (scope.type === "tag" && (i.tags ?? []).includes(scope.name)) ||
      (scope.type === "person" && (i.people ?? []).some((p) => (p.email?.toLowerCase() ?? p.name?.toLowerCase()) === scope.key)) ||
      (scope.type === "company" && i.kind === "meeting" && (i.people ?? []).some((p) => emailDomain(p.email) === scope.domain));
    // "#hiring" searches tags only (prefix match); anything else searches everything, tags included.
    const tq = tagQuery(q);
    const items = (snap?.items ?? []).filter((i) =>
      inScope(i) && (filter === "all" || i.kind === filter) &&
      (!q || (tq !== null ? !tq || (i.tags ?? []).some((t) => t.toLowerCase().startsWith(tq)) : i.text.toLowerCase().includes(q) || i.title.toLowerCase().includes(q) || (i.appName ?? "").toLowerCase().includes(q)
        || (displayName({ bundleId: i.bundleId, url: i.url, appName: i.appName }) ?? "").toLowerCase().includes(q)
        || (i.tags ?? []).some((t) => t.toLowerCase().includes(q.replace(/^#/, "")))
        || (i.people ?? []).some((p) => `${p.name ?? ""} ${p.email ?? ""}`.toLowerCase().includes(q)))));
    const out: { label: string; items: FeedItem[] }[] = [];
    for (const it of items) {
      const label = dayLabel(it.date);
      const last = out[out.length - 1];
      if (last?.label === label) last.items.push(it); else out.push({ label, items: [it] });
    }
    return out;
  }, [snap, filter, query, scope]);

  const folders = snap?.folders ?? [];
  const scopeFolder = scope.type === "folder" ? folders.find((f) => f.id === scope.id) : undefined;
  const scopeApp = scope.type === "app" ? apps.find((a) => a.key === scope.key) : undefined;
  const scopePerson = scope.type === "person" ? snap?.people?.find((p) => p.key === scope.key) : undefined;
  const scopeCompany = scope.type === "company" ? snap?.companies?.find((c) => c.domain === scope.domain) : undefined;
  // Everyone at the company, most meetings first.
  const companyPeople = useMemo(() => {
    if (scope.type !== "company") return [];
    const byKey = new Map<string, { key: string; name: string | null; email: string | null; count: number }>();
    for (const it of snap?.items ?? []) {
      if (it.kind !== "meeting") continue;
      for (const p of it.people ?? []) {
        if (emailDomain(p.email) !== scope.domain) continue;
        const key = p.email!.toLowerCase();
        const e = byKey.get(key);
        if (e) { e.count += 1; if (!e.name && p.name) e.name = p.name; } else byKey.set(key, { key, name: p.name, email: p.email, count: 1 });
      }
    }
    return [...byKey.values()].sort((a, b) => b.count - a.count || (a.name ?? a.key).localeCompare(b.name ?? b.key));
  }, [snap, scope]);
  // A deleted folder, app, or person no longer in the feed falls back to Home.
  useEffect(() => {
    if (!snap) return;
    if ((scope.type === "folder" && !scopeFolder) || (scope.type === "app" && !scopeApp) || (scope.type === "person" && !scopePerson) || (scope.type === "company" && !scopeCompany)) {
      setScopeState({ type: "all" });
    }
  }, [snap, scope, scopeFolder, scopeApp, scopePerson, scopeCompany]);

  const nav: [Filter, string, React.FC, number | undefined][] = [
    ["all", "Home", Icons.home, undefined],
    ["dictation", "Dictations", Icons.dictation, snap?.counts.dictation],
    ["meeting", "Meetings", Icons.meeting, snap?.counts.meeting],
    ["memo", "Memos", Icons.memo, snap?.counts.memo],
  ];

  const goTo = (s: Scope, f: Filter = "all") => { setScope(s); setFilter(f); setQuery(""); };
  const openItem = (it: FeedItem) => {
    if (it.kind === "meeting") { openMeeting(it.id); return; }
    setScope({ type: "all" }); setFilter("all"); setQuery(""); setOpenId(it.id);
    // After the list re-renders with the item in it.
    requestAnimationFrame(() => requestAnimationFrame(() => {
      const row = document.querySelector<HTMLElement>(`[data-item-id="${CSS.escape(it.id)}"]`);
      row?.scrollIntoView({ block: "center" });
      row?.querySelector<HTMLElement>(".row-hit")?.focus({ preventScroll: true });
    }));
  };
  const commands: Command[] = [];
  {
    const m = meetings;
    const f = m.focus;
    const near = f && (m.focusStatus === "now" || m.focusStatus === "soon");
    if (m.recording) {
      commands.push({ id: "stop", group: "Actions", label: "Stop recording", icon: <Icons.x />, keywords: "meeting end finish done", run: () => { m.stop(); } });
      commands.push({ id: "pause", group: "Actions", label: live?.paused ? "Resume recording" : "Pause recording", icon: live?.paused ? <Icons.play /> : <Icons.pause />, keywords: "meeting", run: () => { m.togglePause(); } });
      commands.push({ id: "bookmark", group: "Actions", label: "Bookmark this moment", icon: <Icons.bookmark />, keywords: "meeting mark timestamp", run: () => { m.bookmark(); } });
      if (near && f.url) commands.push({ id: "join", group: "Actions", label: `Join ${f.title}`, icon: <Icons.meeting />, keywords: "call video open link", run: () => m.join(f.id) });
    } else if (live?.phase !== "processing") {
      if (near && f.url) commands.push({ id: "join", group: "Actions", label: `Join and record ${f.title}`, icon: <Icons.meeting />, keywords: "call video open link meeting start", run: () => { void m.joinAndRecord(f.id); } });
      if (near) commands.push({ id: "record-event", group: "Actions", label: `Record ${f.title}`, icon: <Icons.meeting />, keywords: "meeting start", run: () => { m.record(f.id); } });
      commands.push({ id: "record", group: "Actions", label: "Record a meeting now", icon: <Icons.meeting />, keywords: "start new meeting quick", run: () => { m.record(); } });
    }
    commands.push(
      { id: "panel", group: "Actions", label: panelOpen ? "Hide meeting panel" : "Show meeting panel", icon: <Icons.panel />, keywords: "notes side", run: togglePanel },
      { id: "new-folder", group: "Actions", label: "New folder", icon: <Icons.plus />, keywords: "create organize", run: () => setNewFolderFor("sidebar") },
      { id: "import", group: "Actions", label: "Import from…", icon: <Icons.download />, keywords: "granola otter fireflies", run: () => setImportOpen(true) },
      { id: "sidebar", group: "Actions", label: sidebarInline || drawerOpen ? "Hide sidebar" : "Show sidebar", icon: <Icons.sidebar />, shortcut: "⌘\\", run: toggleSidebar },
      { id: "settings", group: "Actions", label: "Settings", icon: <Icons.gear />, keywords: "preferences general dock login beta", run: () => openSettings("general") },
      { id: "settings:dictation", group: "Actions", label: "Dictation settings", icon: <Icons.dictation />, keywords: "preferences hotkey models", run: () => openSettings("dictation") },
      { id: "settings:memos", group: "Actions", label: "Memo settings", icon: <Icons.memo />, keywords: "preferences", run: () => openSettings("memos") },
      { id: "settings:meetings", group: "Actions", label: "Meeting settings", icon: <Icons.meeting />, keywords: "preferences calendar detect", run: () => openSettings("meetings") },
      { id: "settings:ai", group: "Actions", label: "AI & Processing", icon: <Icons.cpu />, keywords: "settings ai model engine apple intelligence ollama lm studio local byok api key claude codex cli cleanup ask", run: () => openSettings("ai") },
      { id: "settings:diagnostics", group: "Actions", label: "Diagnostics", icon: <Icons.pulse />, keywords: "settings logs report bug", run: () => openSettings("diagnostics") },
      { id: "help", group: "Actions", label: "Help & support", icon: <Icons.help />, keywords: "support contact feedback", run: () => legacy("support") },
      { id: "diagnostics", group: "Actions", label: "Export diagnostic report", icon: <Icons.download />, keywords: "logs bug", run: () => call("app.exportDiagnostics") },
    );
    nav.forEach(([key, label, Icon]) => commands.push({ id: `nav:${key}`, group: "Go to", label, icon: <Icon />, run: () => goTo({ type: "all" }, key) }));
    folders.forEach((fo) => commands.push({ id: `folder:${fo.id}`, group: "Go to", label: fo.name, icon: <Icons.folder />, keywords: "folder", run: () => goTo({ type: "folder", id: fo.id }) }));
    (snap?.people ?? []).forEach((p) => commands.push({ id: `person:${p.key}`, group: "Go to", label: p.name, icon: <Icons.account />, keywords: `person people ${p.email ?? ""}`, run: () => goTo({ type: "person", key: p.key }) }));
    (snap?.companies ?? []).forEach((c) => commands.push({ id: `company:${c.domain}`, group: "Go to", label: c.name, icon: <Icons.folder />, keywords: `company ${c.domain}`, run: () => goTo({ type: "company", domain: c.domain }) }));
    (snap?.tags ?? []).forEach((t) => commands.push({ id: `tag:${t.name}`, group: "Go to", label: `#${t.name}`, icon: <Icons.tag />, keywords: "tag", run: () => goTo({ type: "tag", name: t.name }) }));
    commands.push(
      { id: "space", group: "Go to", label: "Space", icon: <Icons.space />, run: () => legacy("space") },
      { id: "ai-apps", group: "Go to", label: "AI apps (MCP)", icon: <Icons.mcpLogo />, keywords: "settings mcp claude codex cursor connect local ai", run: openAIApps },
      { id: "insights", group: "Go to", label: "Insights", icon: <Icons.insights />, keywords: "stats apps speaking time words", run: openInsights },
      { id: "vault", group: "Go to", label: "Vault", icon: <Icons.vault />, keywords: "transcripts archive", run: openVault },
      { id: "vocabulary", group: "Go to", label: "Vocabulary", icon: <Icons.words />, keywords: "settings dictionary words", run: () => openSettings("vocabulary") },
      { id: "account", group: "Go to", label: "Backup & Support", icon: <Icons.download />, keywords: "backup vault export import support offline", run: () => openSettings("account") },
    );
  }
  const mcpActive = Boolean(mcpStatus?.active);
  // The light on the MCP icon: green all connected, yellow an app needs a
  // refresh, red the server doesn't answer. No light when off or unchecked.
  const mcpHealth = mcpStatus?.health ?? (mcpActive ? "unknown" : "off");
  const mcpTip = !mcpActive ? "Connect Claude, Codex and other AI apps (MCP)"
    : mcpHealth === "ok" ? "AI apps connected" : mcpHealth === "warn" ? "An AI app needs a refresh" : mcpHealth === "error" ? "Resonant's MCP server isn't answering" : "AI apps (MCP)";
  const effectiveMicName = activeMicName ?? (meetings.recording ? live?.micName ?? null : null);

  return (
    <Tooltip.Provider delay={250}>
      <div className={"win" + (sidebarInline ? "" : " no-side") + (drawerOpen ? " drawer-open" : "")}>
        {drawerOpen && <div className="drawer-scrim" onClick={() => setDrawerOpen(false)} aria-hidden="true" />}
        <aside className="side" ref={sideRef} aria-label="Sidebar" {...(!sidebarInline && !drawerOpen ? { inert: true } : {})}>
          <div className="titlebar side-tb" data-drag>
            <button className="tb-btn" onClick={toggleSidebar} aria-label={drawerOpen ? "Close sidebar" : "Hide sidebar"} title={`${drawerOpen ? "Close" : "Hide"} sidebar (⌘\\)`}><Icons.sidebar /></button>
          </div>
          {sideMode === "settings" ? (
            <>
              <button type="button" className="side-back" onClick={goHome} title="Back to Home (Esc)">
                <Icons.back />Back to Home
              </button>
              <div className={"side-scroll side-mode" + (sideAnim ? ` in-${sideAnim}` : "")} key="settings">
                <div className="nav-h eyebrow" id="side-settings-h">Settings</div>
                <nav className="nav" aria-labelledby="side-settings-h">
                  {SETTINGS_PAGES.map((pg) => (
                    <button key={pg.id} aria-current={settingsPage === pg.id ? "page" : undefined} onClick={() => openSettings(pg.id)}>
                      {pg.icon()}<span className="nav-l">{pg.label}</span>
                    </button>
                  ))}
                </nav>
              </div>
            </>
          ) : (
            <>
              <label className="search">
                <Icons.search />
                <input
                  placeholder="Search"
                  value={query}
                  onChange={(e) => { setQuery(e.target.value); if (view !== "feed") setView("feed"); }}
                  aria-label="Search everything"
                />
                {!query && <button className="search-k kbd" onClick={() => setCmdkOpen(true)} aria-label="⌘K, open command menu" title="Command menu (⌘K)">⌘K</button>}
              </label>
              <div className={"side-scroll side-mode" + (sideAnim ? ` in-${sideAnim}` : "")} key="home">
                <nav className="nav" aria-label="Browse">
                  {nav.map(([key, label, Icon, count]) => (
                    <button key={key} aria-current={view === "feed" && scope.type === "all" && filter === key ? "page" : undefined} onClick={() => { setScope({ type: "all" }); setFilter(key); }}>
                      <Icon />{label}{count != null && <span className="c">{count}</span>}
                    </button>
                  ))}
                </nav>
                <SidebarLibrary
                  folders={folders}
                  companies={snap?.companies ?? []}
                  people={snap?.people ?? []}
                  tags={snap?.tags ?? []}
                  scope={scope}
                  setScope={setScope}
                  active={view === "feed"}
                  onNewFolder={() => setNewFolderFor("sidebar")}
                  onRename={(f) => setRenaming(f)}
                  onDelete={(f) => setDeleting(f)}
                />
              </div>
            </>
          )}
          {/* Utilities live in one quiet strip above you, the same in both modes. */}
          <div className="side-tools" role="toolbar" aria-label="Insights, Vault and Settings">
            <SideTool label="Insights" onClick={openInsights}><Icons.insights /></SideTool>
            <SideTool label="Vault" current={view === "vault"} onClick={openVault}><Icons.vault /></SideTool>
            <SideTool label="Settings" current={view === "settings"} onClick={() => openSettings(view === "settings" ? settingsPage : "general", { keepDrawer: true })}><Icons.gear /></SideTool>
          </div>
          <div className="side-foot">
            <Menu.Root>
              <Menu.Trigger className="who">
                <span className="av">{(snap?.firstName ?? "R").slice(0, 1).toUpperCase()}</span>
                <span className="who-t"><b>{snap?.firstName ?? "Resonant"}</b><small>On this Mac</small></span>
              </Menu.Trigger>
              <Menu.Portal>
                <Menu.Positioner side="top" align="start" sideOffset={6}>
                  <Menu.Popup className="menu">
                    <TriggerKeyItem onOpen={() => openSettings("dictation")} />
                    <div className="msep" />
                    <Menu.Item className="mi" onClick={() => openSettings("general")}><Icons.gear />Settings…</Menu.Item>
                    <Menu.Item className="mi" onClick={() => setImportOpen(true)}><Icons.download />Import from…</Menu.Item>
                    <Menu.Item className="mi" onClick={() => openSettings("account")}><Icons.download />Backup &amp; Support</Menu.Item>
                    <Menu.Item className="mi" onClick={() => call("vault.reveal")}><Icons.folder />Reveal Local Vault</Menu.Item>
                    <div className="msep" />
                    <Menu.Item className="mi" onClick={() => call("app.exportDiagnostics")}>Export diagnostic report</Menu.Item>
                  </Menu.Popup>
                </Menu.Positioner>
              </Menu.Portal>
            </Menu.Root>
          </div>
        </aside>

        <main className="main" {...(drawerOpen ? { inert: true } : {})}>
          <div className="titlebar" data-drag>
            <span className="tb-left">
              {!sidebarInline && <button className="tb-btn" ref={showSidebarRef} onClick={toggleSidebar} aria-label="Show sidebar" aria-expanded={drawerOpen} title="Show sidebar (⌘\)"><Icons.sidebar /></button>}
            </span>
            <MeetingController
              panelOpen={panelOpen}
              onTogglePanel={togglePanel}
              onOpenMeetings={() => { setScope({ type: "all" }); setFilter("meeting"); }}
            />
            <span className="tb-right">
              <Tooltip.Root>
                <Tooltip.Trigger
                  render={
                    <button
                      className={"mcp-pill" + (mcpActive ? " active" : "")}
                      aria-current={view === "settings" && settingsPage === "mcp" ? "page" : undefined}
                      onClick={() => openAIApps()}
                      aria-label={`AI apps (MCP): ${mcpTip}`}
                    >
                      <Icons.mcpLogo size={16} />
                      {mcpActive && mcpHealth !== "unknown" && mcpHealth !== "off" && <span className={"mcp-dot h-" + mcpHealth} aria-hidden="true" />}
                    </button>
                  }
                />
                <Tooltip.Portal>
                  <Tooltip.Positioner side="bottom" align="end" sideOffset={8}>
                    <Tooltip.Popup className="tip">
                      {mcpTip}
                    </Tooltip.Popup>
                  </Tooltip.Positioner>
                </Tooltip.Portal>
              </Tooltip.Root>
              <DictationStatus
                recording={recording}
                startedAt={recordingSince}
                source={audioSource}
                micName={effectiveMicName}
                meetingRecording={meetings.recording && !live?.paused}
              />
            </span>
          </div>
          <div className={"main-body" + (panelOpen ? " with-panel" : "")}>
            <div className={"content" + (view === "settings" ? " is-settings" : "") + (view === "meeting" && meetingId ? " is-meeting" : "")} ref={mainScroll}>
              {view === "settings" ? (
                settingsPage === "vocabulary" ? <VocabularyScreen onBack={sidebarInline ? undefined : goHome} />
                : settingsPage === "mcp" ? <AIAppsScreen onBack={sidebarInline ? undefined : goHome} />
                : settingsPage === "ai" ? <AIProcessingScreen onBack={sidebarInline ? undefined : goHome} onOpenMCP={() => openAIApps()} />
                : (
                  <SettingsScreen
                    page={settingsPage}
                    onBack={sidebarInline ? undefined : goHome}
                    onOpenImport={() => setImportOpen(true)}
                  />
                )
              ) : view === "vault" ? (
                <VaultScreen
                  onOpenImport={() => setImportOpen(true)}
                  onOpenMcp={() => openAIApps()}
                  onOpenSettings={() => openSettings("general")}
                />
              ) : view === "meeting" && meetingId ? (
                <MeetingDetailScreen
                  id={meetingId}
                  item={snap?.items.find((i) => i.id === meetingId)}
                  folders={folders}
                  backLabel={scope.type === "folder" ? scopeFolder?.name ?? "Back"
                    : scope.type === "person" ? scopePerson?.name ?? "Back"
                    : scope.type === "app" ? scopeApp?.name ?? "Back"
                    : scope.type === "company" ? scopeCompany?.name ?? "Back"
                    : scope.type === "tag" ? `#${scope.name}`
                    : filter === "meeting" ? "Meetings" : "Home"}
                  onBack={closeMeeting}
                  onOpenPerson={(key) => { if (snap?.people?.some((p) => p.key === key)) goTo({ type: "person", key }); }}
                  onNewFolder={(x) => setNewFolderFor(x)}
                  onEditTags={(x) => setTagging(x)}
                  onDelete={handleDeleteItem}
                  onOpenSettings={() => openSettings("meetings")}
                />
              ) : (
                <section className="col">
                  {scope.type === "all" ? (
                    <>
                      <span className="eyebrow">{new Date().toLocaleDateString([], { weekday: "short", day: "numeric", month: "short" })}</span>
                      <h1>{greeting()}{snap?.firstName ? `, ${snap.firstName}` : ""}. <span>{(snap?.wordsToday ?? 0).toLocaleString()} words today.</span></h1>
                    </>
                  ) : (
                    <>
                      {scope.type !== "person" && (
                        <span className="eyebrow">{scope.type === "folder" ? "Folder" : scope.type === "app" ? "App" : scope.type === "company" ? "Company" : "Tag"}</span>
                      )}
                      <h1>
                        {scope.type === "person" && scopePerson && <PersonFace className="face h1-face" name={scopePerson.name} email={scopePerson.email} letters={2} />}
                        {scope.type === "company" && scopeCompany && <CompanyMark className="h1-co" size={28} domain={scopeCompany.domain} name={scopeCompany.name} />}
                        {scope.type === "folder" ? scopeFolder?.name : scope.type === "app" ? scopeApp?.name : scope.type === "tag" ? `#${scope.name}` : scope.type === "company" ? scopeCompany?.name : scopePerson?.name}{" "}
                        <span>{itemCount(groups.reduce((n, g) => n + g.items.length, 0))}</span>
                      </h1>
                      {scope.type === "person" && scopePerson?.email && <p className="person-email">{scopePerson.email}</p>}
                      {scope.type === "company" && scopeCompany && (
                        <>
                          <p className="person-email">{scopeCompany.domain}</p>
                          {companyPeople.length > 0 && (
                            <ul className="co-people" aria-label={`People at ${scopeCompany.name}`}>
                              {companyPeople.map((p) => {
                                const known = snap?.people?.some((x) => x.key === p.key);
                                const body = <><PersonFace className="face" name={p.name} email={p.email} letters={2} /><span className="co-p-n">{p.name ?? p.email}</span><span className="co-p-c">{p.count}</span></>;
                                return (
                                  <li key={p.key}>
                                    {known ? <button onClick={() => goTo({ type: "person", key: p.key })} title={p.email ?? undefined}>{body}</button>
                                      : <span className="co-p" title={p.email ?? undefined}>{body}</span>}
                                  </li>
                                );
                              })}
                            </ul>
                          )}
                        </>
                      )}
                    </>
                  )}

                  <div className="tabs-bar">
                    <Tabs.Root value={filter} onValueChange={(v) => setFilter(v as Filter)}>
                      <Tabs.List className="tabs">
                        <Tabs.Tab className="tab" value="all">All</Tabs.Tab>
                        <Tabs.Tab className="tab" value="dictation">Dictations</Tabs.Tab>
                        <Tabs.Tab className="tab" value="meeting">Meetings</Tabs.Tab>
                        <Tabs.Tab className="tab" value="memo">Memos</Tabs.Tab>
                        <Tabs.Indicator className="tab-ind" />
                      </Tabs.List>
                    </Tabs.Root>
                    {filter !== "all" && (
                      <IconTip label={FILTER_SETTINGS[filter].label} side="top">
                        <button type="button" className="tabs-gear" aria-label={FILTER_SETTINGS[filter].label} onClick={() => openSettings(FILTER_SETTINGS[filter].page)}>
                          <Icons.gear />
                        </button>
                      </IconTip>
                    )}
                  </div>

                  {snap && groups.length === 0 && (
                    <div className="empty">
                      {query ? <>Nothing matches “{query}”.</>
                        : tagQuery(query) !== null ? <>No items tagged “{query.trim()}”.</>
                        : scope.type === "folder" ? <>No meetings here yet. Drag a meeting onto the folder in the sidebar, or pick it in a meeting’s ⋯ menu.</>
                        : scope.type !== "all" ? <>Nothing here yet.</>
                        : <>Nothing here yet. Hold <span className="kbd">fn</span> anywhere and start talking.</>}
                    </div>
                  )}
                  {groups.map((g) => (
                    <div key={g.label}>
                      <div className="group-h eyebrow"><span>{g.label}</span><span>{g.items.length}</span></div>
                      <div className="rows">
                        {g.items.map((it) => (
                          <Row key={it.id} it={it} open={openId === it.id} onToggle={() => it.kind === "meeting" ? openMeeting(it.id) : setOpenId(openId === it.id ? null : it.id)}
                            folders={folders} onNewFolder={(x) => setNewFolderFor(x)} onEditTags={(x) => setTagging(x)}
                            onDelete={handleDeleteItem} onAutoTagged={load}
                            dismissed={dismissedSugg.has(it.id)} onDismiss={() => setDismissedSugg(new Set(dismissedSugg).add(it.id))} />
                        ))}
                      </div>
                    </div>
                  ))}
                </section>
              )}
            </div>
            {panelOpen && <MeetingPanel onClose={togglePanel} onOpenMcp={() => openAIApps()} />}
          </div>
        </main>
      </div>
      <CommandPalette open={cmdkOpen} onOpenChange={setCmdkOpen} commands={commands} items={snap?.items ?? []} onOpenItem={openItem} />
      <FolderNameDialog open={newFolderFor !== null} onOpenChange={(o) => !o && setNewFolderFor(null)} title="New folder" submitLabel="Create folder"
        onSubmit={(name) => call("org.createFolder", { name, ...(newFolderFor && newFolderFor !== "sidebar" ? { itemId: newFolderFor.id } : {}) })} />
      <ImportDialog open={importOpen} onOpenChange={setImportOpen} onImported={load} />
      <FolderNameDialog open={renaming !== null} onOpenChange={(o) => !o && setRenaming(null)} title="Rename folder" submitLabel="Rename" initial={renaming?.name ?? ""}
        onSubmit={(name) => call("org.renameFolder", { folderId: renaming!.id, name })} />
      <DeleteFolderDialog folder={deleting} onOpenChange={(o) => !o && setDeleting(null)} />
      <DeleteItemDialog item={deletingItem} onOpenChange={(o) => !o && setDeletingItem(null)} onDeleted={() => {
        if (deletingItem && openId === deletingItem.id) setOpenId(null);
        if (deletingItem && view === "meeting" && meetingId === deletingItem.id) closeMeeting();
        load();
      }} />
      <TagDialog item={tagging} allTags={snap?.tags ?? []} onOpenChange={(o) => !o && setTagging(null)} />
    </Tooltip.Provider>
  );
}
