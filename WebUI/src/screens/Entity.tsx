import { useEffect, useMemo, useRef, useState } from "react";
import { Menu } from "@base-ui/react/menu";
import {
  call,
  type CompanySummary,
  type FeedItem,
  type FilingRuleDTO,
  type FolderSummary,
  type MeetingEvent,
  type Person,
  type PersonSummary,
  type ProjectTemplateSummary,
} from "../bridge";
import { emailDomain, PersonFace } from "../components/PersonFace";
import { Icons } from "../components/Icons";
import { FolderEmojiButton, FolderGlyph, supportsProjectEmoji } from "../components/FolderEmoji";
import { MenuSpecButton, MenuSpecItems, type MenuSpec } from "../components/ContextMenu";
import { CompanyMark, Faces, ITEM_MIME, acceptSuggestion } from "../components/Organize";
import { AddDomainPopover, CompanyPickerPopover, LinkPersonPopover } from "../components/LinkPersonPopover";
import { MergePersonPopover } from "../components/MergePersonPopover";
import { AliasPills, IdentityNoticeBanner } from "../components/PersonIdentity";
import { PersonMergeSlot } from "../components/PersonMergeCard";
import { companyDomainsById, findOftenWithPeople, meetingHasPerson, personAliasIdentities, personIdentityKeys, resolveCompanyMembers } from "../personIdentity";
export { findOftenWithPeople };
import { SectionWelcome } from "../components/Welcome";
import {
  canonicalCompanyId,
  getProjectMeetings,
  groupCompaniesByProject,
  meetingDestination,
} from "../organization";
import { eventStatus, useMeetings, useMeetingsNow } from "../meetings";
import "./entity.css";

const shortDateFmt = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short" });
const shortDateYearFmt = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short", year: "numeric" });
const fullDateFmt = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });
const monthFmt = new Intl.DateTimeFormat(undefined, { month: "long" });
const monthYearFmt = new Intl.DateTimeFormat(undefined, { month: "long", year: "numeric" });
const clockFmt = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" });

export function formatShortDay(iso: string, now: Date = new Date()): string {
  const d = new Date(iso);
  return (d.getFullYear() === now.getFullYear() ? shortDateFmt : shortDateYearFmt).format(d);
}

export function formatRelativeMetDate(iso: string | null, now: Date = new Date()): string {
  if (!iso) return "—";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return "—";
  const start = (x: Date) => new Date(x.getFullYear(), x.getMonth(), x.getDate()).getTime();
  const days = Math.round((start(now) - start(d)) / 86_400_000);
  if (days <= 0) return "Today";
  if (days === 1) return "Yesterday";
  if (days < 14) return `${days} days ago`;
  return formatShortDay(iso, now);
}

export function formatTotalDuration(seconds: number): string {
  if (!seconds || seconds <= 0) return "0m";
  const mins = Math.round(seconds / 60);
  if (mins < 60) return `${Math.max(1, mins)}m`;
  const hrs = Math.floor(mins / 60);
  const rem = mins % 60;
  return rem ? `${hrs}h ${rem}m` : `${hrs}h`;
}

function formatDurationShort(s: number | null): string {
  if (!s || s <= 0) return "";
  const m = Math.round(s / 60);
  if (m < 1) return "<1m";
  if (m < 60) return `${m}m`;
  const h = Math.floor(m / 60);
  const rem = m % 60;
  return rem ? `${h}h ${rem}m` : `${h}h`;
}

export function computeEntityStats(items: FeedItem[], now: Date = new Date()) {
  let totalSeconds = 0;
  let latest: string | null = null;
  let earliest: string | null = null;
  for (const it of items) {
    totalSeconds += it.durationSeconds ?? 0;
    if (!latest || it.date > latest) latest = it.date;
    if (!earliest || it.date < earliest) earliest = it.date;
  }
  return {
    meetings: items.length,
    timeMet: formatTotalDuration(totalSeconds),
    lastMet: formatRelativeMetDate(latest, now),
    lastMetFull: latest ? fullDateFmt.format(new Date(latest)) : undefined,
    firstMet: earliest ? formatShortDay(earliest, now) : "—",
    firstMetFull: earliest ? fullDateFmt.format(new Date(earliest)) : undefined,
  };
}

export interface MonthGroup {
  key: string;
  label: string;
  items: FeedItem[];
}

/** Newest month first. The year only shows when it isn't the current one. */
export function groupMeetingsByMonth(items: FeedItem[], now: Date = new Date()): MonthGroup[] {
  const sorted = [...items].sort((a, b) => b.date.localeCompare(a.date));
  const groups: MonthGroup[] = [];
  for (const it of sorted) {
    const d = new Date(it.date);
    const key = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}`;
    const label = (d.getFullYear() === now.getFullYear() ? monthFmt : monthYearFmt).format(d);
    const last = groups[groups.length - 1];
    if (last?.key === key) last.items.push(it);
    else groups.push({ key, label, items: [it] });
  }
  return groups;
}

export function filterEntityMeetings(
  items: FeedItem[],
  opts: {
    query: string;
    projectFilter: string;
    withNotes: boolean;
    withTranscript: boolean;
    companyFilter?: string;
    companiesForItem?: (item: FeedItem) => CompanySummary[];
  }
): FeedItem[] {
  const q = opts.query.trim().toLowerCase();
  return items.filter((it) => {
    if (opts.projectFilter === "__unfiled") {
      if ((it.folderIds ?? []).length > 0) return false;
    } else if (opts.projectFilter) {
      if (!(it.folderIds ?? []).includes(opts.projectFilter)) return false;
    }
    if (opts.companyFilter === "__no_company") {
      if ((opts.companiesForItem?.(it) ?? []).length > 0) return false;
    } else if (opts.companyFilter) {
      const target = opts.companyFilter.toLowerCase();
      if (!(opts.companiesForItem?.(it) ?? []).some((c) => canonicalCompanyId(c).toLowerCase() === target)) {
        return false;
      }
    }
    if (opts.withNotes && !it.hasNotes && !it.notesPreview) return false;
    if (opts.withTranscript && !it.hasTranscript) return false;
    if (!q) return true;
    return (
      it.title.toLowerCase().includes(q) ||
      it.text.toLowerCase().includes(q) ||
      (it.notesPreview ?? "").toLowerCase().includes(q) ||
      (it.appName ?? "").toLowerCase().includes(q) ||
      (it.tags ?? []).some((t) => t.toLowerCase().includes(q.replace(/^#/, ""))) ||
      (it.people ?? []).some((p) => `${p.name ?? ""} ${p.email ?? ""}`.toLowerCase().includes(q)) ||
      (opts.companiesForItem?.(it) ?? []).some(
        (c) => c.name.toLowerCase().includes(q) || c.domain.toLowerCase().includes(q)
      )
    );
  });
}

export function isUnfiledRecentMeeting(it: FeedItem, now: Date = new Date()): boolean {
  if (it.kind !== "meeting" || (it.folderIds ?? []).length > 0) return false;
  const ageMs = now.getTime() - new Date(it.date).getTime();
  return ageMs <= 30 * 86_400_000;
}

/** Whole lines that carry no gist: empty-state sentences and bare section headings. */
const FILLER_LINES = new Set([
  "meeting notes captured", "no notes or speech captured yet", "no notes yet", "recording only",
  "context and introductions", "context & introductions", "overview", "summary",
  "discussion", "next steps", "action items", "decisions", "key discussion points", "follow-ups",
]);
/** Template headers ("… with Speaker 2", "… with mail@… (23m)") and single-word keyword dumps. */
const SPEAKER_WITH_RE = /\bwith\s+(?:[^()\n]*,\s*)?speaker\s*\d+(?:\s*,\s*[^().\n]+)*(?:\s*\(\d+m\))?\.?$/i;
const CAPITALIZED_THEM_WITH_RE = /\bwith\s+(?:[^()\n]*,\s*)?Them(?:\s*,\s*[^().\n]+)*(?:\s*\(\d+m\))?\.?$/;
const EMAIL_DURATION_WITH_RE = /\bwith\s+[^()\n]*@[^()\n]*\(\d+m\)\.?$/i;
const SINGLE_WORD_KEYWORDS_RE = /^[a-z0-9_-]+(?:,\s*[a-z0-9_-]+){0,3}\.?$/i;
const PARTICIPANT_CHUNK_RE = /^(?:Them|You|[Ss]peaker\s*\d+|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}|\p{Lu}[\p{L}\p{M}'’.-]*(?:\s+(?:and|&|\p{Lu}[\p{L}\p{M}'’.-]*)){0,3})$/u;

function isLegacyParticipantTail(rawTail: string, requireDuration: boolean): boolean {
  let tail = rawTail.trim().replace(/\.$/, "").trim();
  const dur = / \(\d+m\)$/.exec(tail);
  if (dur) tail = tail.slice(0, dur.index).trim();
  else if (requireDuration) return false;
  if (!tail || /[!?;:]|[.!?]\s+/.test(tail)) return false;
  const parts = tail.split(",").map((s) => s.trim());
  return parts.length >= 1 && parts.length <= 4 && parts.every((p) => PARTICIPANT_CHUNK_RE.test(p));
}

function isTitleWithHeader(rawText: string, lowerText: string, normTitle: string, requireDuration: boolean): boolean {
  if (!normTitle || /[.!?]\s+/.test(rawText) || !lowerText.startsWith(`${normTitle} with `)) return false;
  const withIdx = rawText.toLowerCase().indexOf(" with ", normTitle.length);
  const idx = withIdx >= 0 ? withIdx : rawText.toLowerCase().indexOf(" with ");
  return idx >= 0 && isLegacyParticipantTail(rawText.slice(idx + 6), requireDuration);
}

function hasLegacyPrefix(lowerPrefix: string, rawPrefix: string, normTitle: string, multipleKeywords: boolean): boolean {
  if (/\(\d+m\)$/.test(lowerPrefix) || isRawHeaderNoise(rawPrefix)) return true;
  if (!multipleKeywords || !normTitle) return false;
  return lowerPrefix === normTitle || isTitleWithHeader(rawPrefix, lowerPrefix, normTitle, false);
}

/** True for legacy `buildOverviewSentence` outputs ("Discussion focused on…" or "<prefix> focused on k1, k2"). */
function isFocusedOnNoise(cleaned: string, normTitle: string): boolean {
  const lower = cleaned.toLowerCase();
  if (lower.startsWith("discussion focused on ")) {
    return SINGLE_WORD_KEYWORDS_RE.test(lower.slice("discussion focused on ".length).trim());
  }
  const idx = lower.indexOf(" focused on ");
  if (idx < 0) return false;
  const rawPrefix = cleaned.slice(0, idx).trim();
  const suffix = lower.slice(idx + " focused on ".length).trim();
  if (/[.!?]\s+/.test(rawPrefix) || !SINGLE_WORD_KEYWORDS_RE.test(suffix)) return false;
  return hasLegacyPrefix(lower.slice(0, idx).trim(), rawPrefix, normTitle, suffix.includes(","));
}

/** Lowercased text without Markdown marks, extra spaces or closing punctuation. */
function normalizeSummaryText(text: string): string {
  return text.replace(/\*\*/g, "").replace(/__/g, "").replace(/`/g, "")
    .replace(/^[\s#>*-]+/, "").replace(/\s+/g, " ").replace(/[\s.:]+$/, "").toLowerCase();
}

function isRawHeaderNoise(cleaned: string): boolean {
  return SPEAKER_WITH_RE.test(cleaned) || CAPITALIZED_THEM_WITH_RE.test(cleaned) || EMAIL_DURATION_WITH_RE.test(cleaned);
}

function isTitleEchoNoise(rawText: string, rawTitle: string, cleaned: string, norm: string, normTitle: string): boolean {
  if (!normTitle) return false;
  if (norm === normTitle) return true;
  if (norm.startsWith(normTitle) && /^\(\d+m\)$/.test(norm.slice(normTitle.length).trim())) return true;
  const marker = rawTitle ? `**${rawTitle}** with ` : "";
  if (marker && rawText.trim().startsWith(marker)) {
    return isLegacyParticipantTail(rawText.trim().slice(marker.length), false);
  }
  return isTitleWithHeader(cleaned, cleaned.toLowerCase(), normTitle, true);
}

/** True for generated filler that says nothing about the meeting: template
 *  sentences, speaker or email headers, the title again, a bare section heading. */
export function isSyntheticSummaryNoise(text: string, title?: string): boolean {
  const cleaned = text.replace(/\*\*/g, "").replace(/__/g, "").replace(/`/g, "").replace(/\s+/g, " ").trim();
  const norm = normalizeSummaryText(text);
  const rawTitle = (title ?? "").trim();
  const normTitle = normalizeSummaryText(rawTitle);
  if (!norm || FILLER_LINES.has(norm) || isRawHeaderNoise(cleaned)) return true;
  if (!/[\r\n]/.test(text) && isFocusedOnNoise(cleaned, normTitle)) return true;
  return isTitleEchoNoise(text, rawTitle, cleaned, norm, normTitle);
}

/** Older items carry no notes fields at all; their text is the only gist there is. */
function legacyGist(it: FeedItem): string {
  const isLegacy = [it.notesPreview, it.hasNotes, it.hasTranscript].every((v) => v === undefined);
  const text = it.text.trim();
  return isLegacy && text !== it.title.trim() ? text : "";
}

/** The gist under a meeting title, or null when there is nothing worth a second line. */
export function previewLine(it: FeedItem): { text: string; muted: boolean } | null {
  const notes = it.notesPreview?.trim() ?? "";
  if (!isSyntheticSummaryNoise(notes, it.title)) return { text: notes, muted: false };
  if (!it.hasNotes && it.hasTranscript) return { text: "Transcript only", muted: true };
  const legacy = legacyGist(it);
  return isSyntheticSummaryNoise(legacy, it.title) ? null : { text: legacy, muted: false };
}

function EntityNextEventRow({ matchName }: { matchName: string }) {
  const { data, busy, record, join } = useMeetings();
  const now = useMeetingsNow();
  const needle = matchName.trim().toLowerCase();
  if (!data || needle.length < 3) return null;
  const upcoming = data.events.find((ev: MeetingEvent) => {
    const startMs = new Date(ev.start).getTime();
    const diff = startMs - now;
    if (diff < -15 * 60_000 || diff > 7 * 86_400_000) return false;
    return eventStatus(ev, now) !== "past" && ev.title.toLowerCase().includes(needle);
  });
  if (!upcoming) return null;
  return (
    <div className="ent-next">
      <span className="ent-next-tag">NEXT</span>
      <span className="ent-next-title">{upcoming.title}</span>
      <span className="ent-next-time">
        {formatShortDay(upcoming.start, new Date(now))} · {clockFmt.format(new Date(upcoming.start))}
      </span>
      {upcoming.url && (
        <button type="button" className="btn s sm" onClick={() => join(upcoming.id)}>
          Join
        </button>
      )}
      <button type="button" className="btn p sm" disabled={busy} onClick={() => record(upcoming.id)}>
        Record
      </button>
    </div>
  );
}

/** Shared meetings-only timeline body for Project, Company, Person, and Unfiled views. */
function MeetingTimeline({
  title,
  meetings,
  folders,
  companies,
  selfEmails,
  ownDomains,
  hideHeading = false,
  emptyMessage,
  priorityPersonKeys,
  filterMode = "project",
  rowBadgeMode = "project",
  rowMenuSpec,
  onOpenMeeting,
  showNextFor,
  inlineTriage = false,
  templates = [],
  onNewProjectForItem,
}: {
  title: string;
  meetings: FeedItem[];
  folders: FolderSummary[];
  companies?: CompanySummary[];
  selfEmails: Set<string>;
  /** The user's own email domains: their company is on every row, so it is never shown as one. */
  ownDomains?: string[];
  /** Drops the "Meetings N" heading where the page header already counts them. */
  hideHeading?: boolean;
  emptyMessage: string;
  priorityPersonKeys?: Set<string>;
  filterMode?: "project" | "company";
  rowBadgeMode?: "project" | "company";
  rowMenuSpec: (item: FeedItem) => MenuSpec;
  onOpenMeeting: (id: string, tab: "notes" | "transcript", query?: string) => void;
  showNextFor?: string;
  inlineTriage?: boolean;
  templates?: ProjectTemplateSummary[];
  onNewProjectForItem?: (item: FeedItem) => void;
}) {
  const [query, setQuery] = useState("");
  const [projectFilter, setProjectFilter] = useState("");
  const [companyFilter, setCompanyFilter] = useState("");
  const [withNotes, setWithNotes] = useState(false);
  const [withTranscript, setWithTranscript] = useState(false);
  const [activeId, setActiveId] = useState<string | null>(null);
  const searchRef = useRef<HTMLInputElement>(null);

  const companiesList = companies ?? [];
  const ownDomainSet = useMemo(
    () => new Set((ownDomains ?? []).map((d) => d.trim().toLowerCase()).filter(Boolean)),
    [ownDomains]
  );
  // Rows, filter options and counts all read this, so they always agree.
  const companiesForItem = useMemo(() => {
    const isOwn = (co: CompanySummary) => {
      const coDomains = [co.domain, ...(co.domains ?? [])].map((d) => d.trim().toLowerCase()).filter(Boolean);
      return coDomains.length > 0 && coDomains.every((d) => ownDomainSet.has(d));
    };
    const cache = new WeakMap<FeedItem, CompanySummary[]>();
    return (it: FeedItem): CompanySummary[] => {
      const hit = cache.get(it);
      if (hit) return hit;
      const resolved = meetingDestination(it, folders, companiesList).companies.filter((co) => !isOwn(co));
      cache.set(it, resolved);
      return resolved;
    };
  }, [folders, companiesList, ownDomainSet]);

  const projectCounts = useMemo(() => {
    const map = new Map<string, number>();
    let unfiled = 0;
    for (const m of meetings) {
      const fid = m.folderIds?.[0];
      if (fid) map.set(fid, (map.get(fid) ?? 0) + 1);
      else unfiled += 1;
    }
    return { map, unfiled };
  }, [meetings]);

  const companyCounts = useMemo(() => {
    if (filterMode !== "company") {
      return { entries: [] as { key: string; company: CompanySummary; count: number }[], noCompany: 0 };
    }
    const map = new Map<string, { company: CompanySummary; count: number }>();
    let noCompany = 0;
    for (const m of meetings) {
      const cos = companiesForItem(m);
      if (cos.length === 0) {
        noCompany += 1;
        continue;
      }
      for (const co of cos) {
        const key = canonicalCompanyId(co).toLowerCase();
        if (!key) continue;
        const prev = map.get(key);
        if (prev) prev.count += 1;
        else map.set(key, { company: co, count: 1 });
      }
    }
    const entries = [...map.entries()]
      .map(([key, val]) => ({ key, ...val }))
      .sort((a, b) => b.count - a.count || a.company.name.localeCompare(b.company.name));
    return { entries, noCompany };
  }, [filterMode, meetings, companiesForItem]);

  const filtered = useMemo(
    () =>
      filterEntityMeetings(meetings, {
        query,
        projectFilter,
        withNotes,
        withTranscript,
        companyFilter: filterMode === "company" ? companyFilter : "",
        companiesForItem,
      }),
    [meetings, query, projectFilter, withNotes, withTranscript, filterMode, companyFilter, companiesForItem]
  );

  const groups = useMemo(() => groupMeetingsByMonth(filtered), [filtered]);
  const folderById = useMemo(() => new Map(folders.map((f) => [f.id, f])), [folders]);

  const activeFilterLabel =
    filterMode === "company"
      ? companyFilter === "__no_company"
        ? "No company"
        : companyFilter
          ? companyCounts.entries.find((e) => e.key === companyFilter.toLowerCase())?.company.name ?? "All companies"
          : "All companies"
      : projectFilter === "__unfiled"
        ? "Unfiled"
        : projectFilter
          ? folderById.get(projectFilter)?.name ?? "All projects"
          : "All projects";

  const isFiltered = Boolean(query.trim() || projectFilter || companyFilter || withNotes || withTranscript);
  const clearFilters = () => {
    setQuery("");
    setProjectFilter("");
    setCompanyFilter("");
    setWithNotes(false);
    setWithTranscript(false);
    searchRef.current?.focus();
  };

  // Flat list matching the exact rendered, filtered order for j/k/y triage.
  const flatItems = useMemo(() => groups.flatMap((g) => g.items), [groups]);
  const effectiveActiveId =
    activeId && flatItems.some((i) => i.id === activeId) ? activeId : (flatItems[0]?.id ?? null);

  useEffect(() => {
    if (!inlineTriage) return;
    const onKey = (e: KeyboardEvent) => {
      const targetEl = e.target instanceof Element ? e.target : null;
      if (targetEl?.closest("input, textarea, select, [contenteditable='true'], [contenteditable='plaintext-only'], [contenteditable='']")) return;
      if (document.querySelector("[role='dialog'], [role='alertdialog'], [role='menu']")) return;
      if (flatItems.length === 0) return;

      const curIdx = Math.max(0, flatItems.findIndex((i) => i.id === effectiveActiveId));
      if (e.key === "j" || e.key === "ArrowDown") {
        e.preventDefault();
        const next = flatItems[Math.min(flatItems.length - 1, curIdx + 1)];
        if (next) setActiveId(next.id);
      } else if (e.key === "k" || e.key === "ArrowUp") {
        e.preventDefault();
        const prev = flatItems[Math.max(0, curIdx - 1)];
        if (prev) setActiveId(prev.id);
      } else if (e.key === "y") {
        const it = flatItems[curIdx];
        const sugg = it?.suggestions?.[0];
        if (it && sugg) {
          e.preventDefault();
          void acceptSuggestion(it, sugg);
        }
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [inlineTriage, flatItems, effectiveActiveId]);

  return (
    <>
      {showNextFor && <EntityNextEventRow matchName={showNextFor} />}

      <div className={"ent-bar" + (hideHeading ? " no-h" : "")}>
        {hideHeading ? (
          <div className="ent-filtered">
            <span role="status">{isFiltered ? `${filtered.length} of ${meetings.length}` : ""}</span>
            {isFiltered && (
              <button type="button" className="md-link" onClick={clearFilters}>
                Clear
              </button>
            )}
          </div>
        ) : (
          <h2 className="md-h">
            Meetings <span className="md-dim">{filtered.length}</span>
          </h2>
        )}
        <div className="ent-tools">
          <label className="md-search">
            <Icons.search />
            <input
              ref={searchRef}
              type="search"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Escape" && query) {
                  e.stopPropagation();
                  setQuery("");
                }
              }}
              placeholder="Search meetings"
              aria-label={`Search ${title} meetings`}
            />
          </label>
          <Menu.Root>
            <Menu.Trigger className="btn g sm">
              <span className="ent-filter-l">{activeFilterLabel}</span>
              <Icons.chevDown />
            </Menu.Trigger>
            <Menu.Portal>
              <Menu.Positioner side="bottom" align="end" sideOffset={4} collisionPadding={8}>
                <Menu.Popup className="menu">
                  <MenuSpecItems
                    entries={[
                      filterMode === "company"
                        ? {
                            type: "radio",
                            value: companyFilter,
                            onValueChange: setCompanyFilter,
                            options: [
                              { value: "", label: "All companies", hint: String(meetings.length) },
                              ...companyCounts.entries.map((e) => ({
                                value: e.key,
                                label: e.company.name,
                                hint: String(e.count),
                              })),
                              ...(companyCounts.noCompany > 0
                                ? [{ value: "__no_company", label: "No company", hint: String(companyCounts.noCompany) }]
                                : []),
                            ],
                          }
                        : {
                            type: "radio",
                            value: projectFilter,
                            onValueChange: setProjectFilter,
                            options: [
                              { value: "", label: "All projects", hint: String(meetings.length) },
                              ...folders
                                .filter((f) => (projectCounts.map.get(f.id) ?? 0) > 0)
                                .map((f) => ({
                                  value: f.id,
                                  label: f.name,
                                  hint: String(projectCounts.map.get(f.id) ?? 0),
                                })),
                              ...(projectCounts.unfiled > 0
                                ? [{ value: "__unfiled", label: "Unfiled", hint: String(projectCounts.unfiled) }]
                                : []),
                            ],
                          },
                      { type: "separator" },
                      {
                        type: "checkbox",
                        label: "With notes",
                        checked: withNotes,
                        onCheckedChange: setWithNotes,
                      },
                      {
                        type: "checkbox",
                        label: "With transcript",
                        checked: withTranscript,
                        onCheckedChange: setWithTranscript,
                      },
                    ]}
                  />
                </Menu.Popup>
              </Menu.Positioner>
            </Menu.Portal>
          </Menu.Root>
        </div>
      </div>

      {filtered.length === 0 ? (
        <div className="empty">
          {isFiltered
            ? "No meetings match the current filters."
            : emptyMessage}
        </div>
      ) : (
        groups.map((g) => (
          <div key={g.key}>
            <div className="group-h">{g.label}</div>
            <div className="rows">
              {g.items.map((it) => {
                const proj = it.folderIds?.[0] ? folderById.get(it.folderIds[0]) : undefined;
                // Filtered to one company, its name on every row would only repeat the filter.
                const rowCompanies = rowBadgeMode === "company" && !companyFilter ? companiesForItem(it) : [];
                const firstCompany = rowCompanies[0];
                const preview = previewLine(it);
                const visiblePeople: Person[] = (it.people ?? []).filter((p) => {
                  const email = p.email?.toLowerCase();
                  return !email || !selfEmails.has(email);
                });
                const sortedPeople = priorityPersonKeys
                  ? [...visiblePeople].sort((a, b) => {
                      const aIn = priorityPersonKeys.has((a.email?.toLowerCase() ?? a.name?.toLowerCase()) || "") ? 0 : 1;
                      const bIn = priorityPersonKeys.has((b.email?.toLowerCase() ?? b.name?.toLowerCase()) || "") ? 0 : 1;
                      return aIn - bIn;
                    })
                  : visiblePeople;
                const passiveSugg = rowBadgeMode === "project" && !proj ? it.suggestions?.[0] : undefined;
                const rowSugg = inlineTriage ? undefined : passiveSugg;
                const hasSub = Boolean(preview || rowSugg);
                // The month header carries the year, so the 44px date column never wraps.
                const rowDay = shortDateFmt.format(new Date(it.date));
                const isSelected = Boolean(inlineTriage) && it.id === effectiveActiveId;
                const spec = rowMenuSpec(it);
                const rowTitle = it.title || it.text || "Meeting";

                return (
                  <div
                    key={it.id}
                    className={"row mrow" + (hasSub ? " has-sub" : "") + (isSelected ? " open" : "")}
                    data-ctx="item"
                    data-ctx-id={it.id}
                    draggable
                    onDragStart={(e) => {
                      e.dataTransfer.setData(ITEM_MIME, it.id);
                      e.dataTransfer.setData("text/plain", rowTitle);
                      e.dataTransfer.effectAllowed = "move";
                    }}
                    onMouseEnter={inlineTriage ? () => setActiveId(it.id) : undefined}
                  >
                    <button
                      type="button"
                      className="row-hit"
                      onClick={() =>
                        query.trim()
                          ? onOpenMeeting(it.id, "transcript", query.trim())
                          : onOpenMeeting(it.id, "notes")
                      }
                    >
                      <span className="t" title={fullDateFmt.format(new Date(it.date))}>
                        {rowDay}
                      </span>
                      <span className="w">
                        <span className="ttl">{rowTitle}</span>
                        {hasSub && (
                          <span className={"sub" + (preview?.muted ? " muted" : "")}>
                            {preview?.text}
                            {rowSugg && (
                              <span className="sub-sugg">{preview ? " · " : ""}{rowSugg.name}?</span>
                            )}
                          </span>
                        )}
                      </span>
                      <span className="row-right">
                        {rowBadgeMode === "company" ? (
                          rowCompanies.length > 0 && (
                            <span
                              className="mrow-co"
                              data-company-id={firstCompany.id || firstCompany.domain}
                              title={rowCompanies.map((c) => c.name).join(", ")}
                            >
                              {firstCompany.name}
                              {rowCompanies.length > 1 ? ` +${rowCompanies.length - 1}` : ""}
                            </span>
                          )
                        ) : (
                          proj && (
                            <span className="proj-chip" title={proj.name}>
                              <FolderGlyph emoji={proj.emoji} />
                              <span>{proj.name}</span>
                            </span>
                          )
                        )}
                        <span className="mrow-date-m">{rowDay}</span>
                        <span className="n">{formatDurationShort(it.durationSeconds)}</span>
                      </span>
                    </button>

                    <span className="row-acts">
                      {sortedPeople.length > 0 && <Faces people={sortedPeople} />}
                      <button
                        type="button"
                        className="row-act"
                        aria-label="Open Transcript"
                        data-tip="Open Transcript"
                        onClick={(e) => {
                          e.stopPropagation();
                          onOpenMeeting(it.id, "transcript", query.trim() || undefined);
                        }}
                      >
                        <Icons.notes />
                      </button>
                      <MenuSpecButton spec={spec} ariaLabel="Organize" />
                    </span>

                    {inlineTriage && (
                      <div className="triage-inline">
                        {passiveSugg ? (
                          <>
                            <FolderGlyph emoji={passiveSugg.folderID ? folderById.get(passiveSugg.folderID)?.emoji : null} />
                            <span>Part of <b>{passiveSugg.name}</b>?</span>
                            <button
                              type="button"
                              className="btn s sm"
                              onClick={() => void acceptSuggestion(it, passiveSugg)}
                            >
                              Yes
                            </button>
                            <Menu.Root>
                              <Menu.Trigger className="btn g sm">Other<Icons.chevDown /></Menu.Trigger>
                              <Menu.Portal>
                                <Menu.Positioner side="bottom" align="start" sideOffset={4} collisionPadding={8}>
                                  <Menu.Popup className="menu">
                                    <MenuSpecItems
                                      entries={[
                                        ...folders.map((f) => ({
                                          type: "item" as const,
                                          label: f.name,
                                          icon: <FolderGlyph emoji={f.emoji} />,
                                          onSelect: () => { void call("org.addToFolder", { itemId: it.id, folderId: f.id }); },
                                        })),
                                        ...(folders.length > 0 ? [{ type: "separator" as const }] : []),
                                        ...templates.filter((t) => !folders.some((f) => f.id === t.id)).slice(0, 4).map((t) => ({
                                          type: "item" as const,
                                          label: `+ ${t.name}`,
                                          onSelect: () => { void call("org.createFolder", { name: t.name, templateId: t.id, origin: "template", itemId: it.id }); },
                                        })),
                                        ...(onNewProjectForItem ? [{
                                          type: "item" as const,
                                          label: "New project…",
                                          icon: <Icons.plus />,
                                          onSelect: () => onNewProjectForItem(it),
                                        }] : []),
                                      ]}
                                    />
                                  </Menu.Popup>
                                </Menu.Positioner>
                              </Menu.Portal>
                            </Menu.Root>
                            <button
                              type="button"
                              className="md-ia"
                              aria-label="Dismiss suggestion"
                              onClick={() => void call("org.dismissFilingSuggestion", { meetingId: it.id })}
                            >
                              <Icons.x />
                            </button>
                            <span className="why">{passiveSugg.reason}</span>
                          </>
                        ) : (
                          <Menu.Root>
                            <Menu.Trigger className="proj-chip">
                              <Icons.plus />
                              <span>Add to project</span>
                            </Menu.Trigger>
                            <Menu.Portal>
                              <Menu.Positioner side="bottom" align="start" sideOffset={4} collisionPadding={8}>
                                <Menu.Popup className="menu">
                                  <MenuSpecItems
                                    entries={[
                                      ...folders.map((f) => ({
                                        type: "item" as const,
                                        label: f.name,
                                        icon: <FolderGlyph emoji={f.emoji} />,
                                        onSelect: () => { void call("org.addToFolder", { itemId: it.id, folderId: f.id }); },
                                      })),
                                      ...(onNewProjectForItem ? [{
                                        type: "item" as const,
                                        label: "New project…",
                                        icon: <Icons.plus />,
                                        onSelect: () => onNewProjectForItem(it),
                                      }] : []),
                                    ]}
                                  />
                                </Menu.Popup>
                              </Menu.Positioner>
                            </Menu.Portal>
                          </Menu.Root>
                        )}
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          </div>
        ))
      )}
    </>
  );
}

export function CompanyScreen({
  company,
  companies,
  people,
  items,
  folders,
  assignedFolder = null,
  selfEmails,
  ownDomains,
  headerMenu,
  rowMenuSpec,
  pendingAction = null,
  onClearPendingAction,
  onBack,
  onOpenPerson,
  onOpenMeeting,
  onRemoveDomain,
  onAssignToProject,
}: {
  company: CompanySummary;
  companies: CompanySummary[];
  people: PersonSummary[];
  items: FeedItem[];
  folders: FolderSummary[];
  assignedFolder?: FolderSummary | null;
  selfEmails: Set<string>;
  ownDomains: string[];
  headerMenu: MenuSpec;
  rowMenuSpec: (item: FeedItem) => MenuSpec;
  pendingAction?: "link-person" | "add-domain" | null;
  onClearPendingAction?: () => void;
  onBack: () => void;
  onOpenPerson: (key: string) => void;
  onOpenMeeting: (id: string, tab: "notes" | "transcript", query?: string) => void;
  onRemoveDomain?: (domain: string) => Promise<void>;
  onAssignToProject?: (folderId: string | null) => void;
}) {
  const companyId = company.id || `co_dom_${company.domain}`;
  const companyDomains = company.domains?.length ? company.domains : company.domain ? [company.domain] : [];
  const [peopleExpanded, setPeopleExpanded] = useState(false);
  const [maxPeopleVisible, setMaxPeopleVisible] = useState(6);
  const peopleListRef = useRef<HTMLUListElement>(null);
  const [linkPersonOpen, setLinkPersonOpen] = useState(false);
  const [addDomainOpen, setAddDomainOpen] = useState(false);
  const [statusNotice, setStatusNotice] = useState<{ label: string; undo?: () => Promise<boolean> } | null>(null);
  const [undoBusy, setUndoBusy] = useState(false);
  const timerRef = useRef<number | null>(null);
  const prevCompanyIdRef = useRef(companyId);

  useEffect(() => {
    if (prevCompanyIdRef.current === companyId) return;
    prevCompanyIdRef.current = companyId;
    if (timerRef.current !== null) {
      clearTimeout(timerRef.current);
      timerRef.current = null;
    }
    setStatusNotice(null);
    setUndoBusy(false);
    setPeopleExpanded(false);
  }, [companyId]);

  useEffect(() => {
    if (!pendingAction) return;
    if (pendingAction === "link-person") setLinkPersonOpen(true);
    else if (pendingAction === "add-domain") setAddDomainOpen(true);
    onClearPendingAction?.();
  }, [pendingAction, onClearPendingAction]);

  useEffect(() => {
    return () => {
      if (timerRef.current !== null) clearTimeout(timerRef.current);
    };
  }, []);

  const flashNotice = (label: string, undo?: () => Promise<boolean>) => {
    if (timerRef.current !== null) clearTimeout(timerRef.current);
    setUndoBusy(false);
    setStatusNotice({ label, undo });
    timerRef.current = window.setTimeout(() => {
      setStatusNotice(null);
      timerRef.current = null;
    }, 6000);
  };

  const companyMeetings = useMemo(
    () =>
      items.filter((it) => {
        if (it.kind !== "meeting") return false;
        if (it.companyIds !== undefined) {
          return it.companyIds.includes(companyId);
        }
        return (it.people ?? []).some((p) => {
          const d = emailDomain(p.email);
          return !!d && companyDomains.includes(d) && !selfEmails.has(p.email?.toLowerCase() ?? "");
        });
      }),
    [items, companyId, companyDomains, selfEmails]
  );

  // Authoritative visible members from Swift (falling back only to people summaries when omitted in fixtures).
  const companyPeople = useMemo(
    () => resolveCompanyMembers(company.members, people, companyId),
    [company.members, people, companyId],
  );

  const priorityKeys = useMemo(() => new Set(companyPeople.map((p) => p.key.toLowerCase())), [companyPeople]);
  const stats = useMemo(() => computeEntityStats(companyMeetings), [companyMeetings]);

  useEffect(() => {
    const el = peopleListRef.current;
    if (!el || typeof ResizeObserver === "undefined") return;
    const update = () => {
      const w = el.clientWidth;
      if (w <= 0) return;
      const cols = Math.max(1, Math.floor((w + 4) / 204));
      setMaxPeopleVisible(cols * 2);
    };
    update();
    const observer = new ResizeObserver(update);
    observer.observe(el);
    return () => observer.disconnect();
  }, [companyPeople.length]);

  const visiblePeople = peopleExpanded ? companyPeople : companyPeople.slice(0, maxPeopleVisible);

  return (
    <section className="md-shell">
      <div className="md-scroll">
        <div className="col md-page">
          <div className="md-top">
            <button type="button" className="scr-back" onClick={onBack}>
              <Icons.back />Home
            </button>
            <span className="md-acts">
              <MenuSpecButton spec={headerMenu} triggerClassName="md-ia" ariaLabel={`${company.name} options`} />
            </span>
          </div>

          <header className="ent-head">
            <div className="ent-mark">
              {company.domain ? (
                <CompanyMark domain={company.domain} name={company.name} className="h1-co" size={40} />
              ) : (
                <span className="h1-co letter" aria-hidden="true">{company.name.slice(0, 1).toUpperCase()}</span>
              )}
            </div>
            <div className="ent-head-w">
              <h1 className="ent-title">{company.name}</h1>
              <div className="ent-sub">
                {companyDomains.map((dom, idx) => (
                  <span key={dom} className="ent-dom">
                    {idx > 0 && <span className="md-sep" aria-hidden="true">·</span>}
                    <span className="md-link">{dom}</span>
                    {companyDomains.length > 1 && (
                      <button
                        type="button"
                        className="ent-dom-x"
                        aria-label={`Remove domain ${dom}`}
                        onClick={() => {
                          void (async () => {
                            try {
                              if (onRemoveDomain) {
                                await onRemoveDomain(dom);
                              } else {
                                await call("org.removeCompanyDomain", { companyId, domain: dom });
                              }
                            } catch (err) {
                              flashNotice(err instanceof Error ? err.message : "Couldn’t remove domain.");
                            }
                          })();
                        }}
                      >
                        <Icons.x />
                      </button>
                    )}
                  </span>
                ))}
                <AddDomainPopover
                  company={company}
                  companies={companies}
                  items={items}
                  open={addDomainOpen}
                  onOpenChange={setAddDomainOpen}
                  onAdded={(label) => flashNotice(label)}
                  trigger={
                    <button type="button" className="md-link ent-acts">
                      + Add domain
                    </button>
                  }
                />
                {onAssignToProject && (folders.length > 0 || assignedFolder) && (
                  <>
                    <span className="md-sep" aria-hidden="true">·</span>
                    <Menu.Root>
                      <Menu.Trigger
                        type="button"
                        className={"md-link ent-proj-chip" + (assignedFolder ? "" : " ent-acts")}
                        data-tip={assignedFolder ? "Change project" : "Assign to a project"}
                      >
                        <FolderGlyph emoji={assignedFolder?.emoji} />
                        <span>{assignedFolder ? assignedFolder.name : "Add to project"}</span>
                      </Menu.Trigger>
                      <Menu.Portal>
                        <Menu.Positioner side="bottom" align="start" sideOffset={4} collisionPadding={8}>
                          <Menu.Popup className="menu">
                            {folders.map((f) => (
                              <Menu.Item key={f.id} className="mi" onClick={() => onAssignToProject(f.id)}>
                                <FolderGlyph emoji={f.emoji} />
                                <span>{f.name}</span>
                                {assignedFolder?.id === f.id && <Icons.check />}
                              </Menu.Item>
                            ))}
                            {assignedFolder && (
                              <>
                                <Menu.Separator className="msep" />
                                <Menu.Item className="mi" onClick={() => onAssignToProject(null)}>
                                  <span>Remove from project</span>
                                </Menu.Item>
                              </>
                            )}
                          </Menu.Popup>
                        </Menu.Positioner>
                      </Menu.Portal>
                    </Menu.Root>
                  </>
                )}
              </div>
            </div>
          </header>

          <dl className="ent-stats">
            <div>
              <dt className="eyebrow">Meetings</dt>
              <dd>{stats.meetings}</dd>
            </div>
            <div>
              <dt className="eyebrow">Time met</dt>
              <dd>{stats.timeMet}</dd>
            </div>
            <div>
              <dt className="eyebrow">Last met</dt>
              <dd title={stats.lastMetFull}>{stats.lastMet}</dd>
            </div>
            <div>
              <dt className="eyebrow">People</dt>
              <dd>{companyPeople.length}</dd>
            </div>
          </dl>

          {company.ruleOffer && (
            <div className="ent-rule-offer">
              <span>
                Always file <b>{company.name}</b> meetings in <b>{company.ruleOffer.folderName}</b>?
              </span>
              <button
                type="button"
                className="btn s sm"
                onClick={() => void call("org.setEntityRule", { kind: "company", value: companyId, folderId: company.ruleOffer!.folderId })}
              >
                Always
              </button>
              <button
                type="button"
                className="btn g sm"
                onClick={() => void call("org.dismissRuleOffer", { companyId })}
              >
                Not now
              </button>
            </div>
          )}

          <section className="ent-sec">
            <div className="ent-sec-h">
              <h2 className="md-h">
                People <span className="md-dim">{companyPeople.length}</span>
              </h2>
              <LinkPersonPopover
                company={company}
                people={people}
                items={items}
                ownDomains={ownDomains}
                open={linkPersonOpen}
                onOpenChange={setLinkPersonOpen}
                onLinked={({ label, undo }) => flashNotice(label, undo)}
                trigger={
                  <button type="button" className="btn g sm">
                    + Link person
                  </button>
                }
              />
            </div>

            {companyPeople.length > 0 && (
              <>
                <ul
                  ref={peopleListRef}
                  className="co-people"
                  aria-label={`People at ${company.name}`}
                >
                  {visiblePeople.map((p) => (
                    <li key={p.key}>
                      <button
                        type="button"
                        data-ctx="person"
                        data-ctx-id={p.key}
                        title={p.email ?? undefined}
                        onClick={() => onOpenPerson(p.key)}
                      >
                        <PersonFace className="face" name={p.name} email={p.email} aliasEmails={p.emails} seed={p.key} companyDomain={company.domain} letters={2} />
                        <span className="co-p-n">{p.name}</span>
                        {p.viaLink && p.domain && <span className="co-p-x">{p.domain}</span>}
                        <span className="co-p-c">{p.count}</span>
                      </button>
                    </li>
                  ))}
                </ul>
                {companyPeople.length > maxPeopleVisible && (
                  <button
                    type="button"
                    className="co-people-more"
                    onClick={() => setPeopleExpanded((e) => !e)}
                  >
                    {peopleExpanded ? "Show fewer" : `Show all ${companyPeople.length}`}
                  </button>
                )}
              </>
            )}

            {statusNotice && (
              <div className="ent-status" role="status">
                <span>{statusNotice.label}</span>
                {statusNotice.undo && (
                  <button
                    type="button"
                    className="md-link"
                    disabled={undoBusy}
                    onClick={async () => {
                      const fn = statusNotice.undo;
                      if (!fn || undoBusy) return;
                      if (timerRef.current !== null) {
                        clearTimeout(timerRef.current);
                        timerRef.current = null;
                      }
                      setUndoBusy(true);
                      try {
                        const applied = await fn();
                        if (applied) {
                          setStatusNotice(null);
                        } else {
                          flashNotice("Couldn’t undo because a newer change superseded it.");
                        }
                      } catch (err) {
                        const msg = err instanceof Error ? err.message : "Couldn’t undo.";
                        setStatusNotice({ label: msg, undo: fn });
                      } finally {
                        setUndoBusy(false);
                      }
                    }}
                  >
                    {undoBusy ? "Undoing…" : "Undo"}
                  </button>
                )}
              </div>
            )}

            {company.linkSuggestion && (
              <div className="ent-sugg">
                <span className="sugg">
                  <button
                    type="button"
                    className="sugg-add"
                    onClick={async () => {
                      const s = company.linkSuggestion!;
                      try {
                        const res = await call("org.setPersonCompany", {
                          email: s.email,
                          companyId,
                          companyName: company.name,
                        });
                        if (res.changed === false || !res.undo) {
                          flashNotice(`${s.name} is already linked`);
                          return;
                        }
                        const undoPayload = res.undo;
                        flashNotice(`${s.name} linked`, async () => {
                          const undoRes = await call("org.undoCompanyLink", undoPayload);
                          return undoRes.changed !== false;
                        });
                      } catch (err) {
                        flashNotice(err instanceof Error ? err.message : "Couldn’t link person.");
                      }
                    }}
                  >
                    <Icons.plus />
                    Link {company.linkSuggestion.name} ({emailDomain(company.linkSuggestion.email)})?
                  </button>
                  <button
                    type="button"
                    className="sugg-x"
                    aria-label={`Dismiss link suggestion for ${company.linkSuggestion.name}`}
                    onClick={() => void call("org.dismissPersonLink", { companyId, email: company.linkSuggestion!.email })}
                  >
                    <Icons.x />
                  </button>
                </span>
                <span className="why">{company.linkSuggestion.reason}</span>
              </div>
            )}
          </section>

          <MeetingTimeline
            title={company.name}
            meetings={companyMeetings}
            folders={folders}
            selfEmails={selfEmails}
            priorityPersonKeys={priorityKeys}
            rowMenuSpec={rowMenuSpec}
            onOpenMeeting={onOpenMeeting}
            showNextFor={company.name}
            emptyMessage={`No meetings with ${company.name} yet. They'll show up here after your first call.`}
          />
        </div>
      </div>
    </section>
  );
}

export function PersonScreen({
  person,
  allPeople,
  companies,
  items,
  folders,
  selfEmails,
  headerMenu,
  rowMenuSpec,
  onBack,
  onOpenPerson,
  onOpenCompany,
  onOpenMeeting,
}: {
  person: PersonSummary;
  allPeople: PersonSummary[];
  companies: CompanySummary[];
  items: FeedItem[];
  folders: FolderSummary[];
  selfEmails: Set<string>;
  headerMenu: MenuSpec;
  rowMenuSpec: (item: FeedItem) => MenuSpec;
  onBack: () => void;
  onOpenPerson: (key: string) => void;
  onOpenCompany: (idOrDomain: string) => void;
  onOpenMeeting: (id: string, tab: "notes" | "transcript", query?: string) => void;
}) {
  // Match every merged identity (key, emails, alias keys); filter keeps each meeting once.
  const identityKeys = useMemo(() => personIdentityKeys(person), [person]);
  const personMeetings = useMemo(
    () => items.filter((it) => it.kind === "meeting" && meetingHasPerson(it, identityKeys)),
    [items, identityKeys]
  );

  const stats = useMemo(() => computeEntityStats(personMeetings), [personMeetings]);
  const oftenWith = useMemo(
    () => findOftenWithPeople(identityKeys, personMeetings, allPeople, selfEmails, 6),
    [identityKeys, personMeetings, allPeople, selfEmails]
  );
  const companyDomainById = useMemo(() => companyDomainsById(companies), [companies]);
  const company = useMemo(
    () =>
      person.companyId
        ? companies.find((c) => (c.id || `co_dom_${c.domain}`) === person.companyId)
        : undefined,
    [companies, person.companyId]
  );

  return (
    <section className="md-shell">
      <div className="md-scroll">
        <div className="col md-page">
          <div className="md-top">
            <button type="button" className="scr-back" onClick={onBack}>
              <Icons.back />Home
            </button>
            <span className="md-acts">
              <MenuSpecButton spec={headerMenu} triggerClassName="md-ia" ariaLabel={`${person.name} options`} />
            </span>
          </div>

          <header className="ent-head">
            <div className="ent-mark">
              <PersonFace className="face h1-face" name={person.name} email={person.email} aliasEmails={person.emails} seed={person.key} companyDomain={company?.domain} letters={2} />
            </div>
            <div className="ent-head-w">
              <h1 className="ent-title">{person.name}</h1>
              <div className="ent-sub">
                {person.email && <span>{person.email}</span>}
                {company && (
                  <>
                    {person.email && <span className="md-sep" aria-hidden="true">·</span>}
                    <button type="button" className="md-link ent-co-chip" onClick={() => onOpenCompany(company.id || company.domain)}>
                      {company.domain && <CompanyMark domain={company.domain} name={company.name} size={14} className="nav-co" />}
                      <span>{company.name}</span>
                    </button>
                  </>
                )}
                <span className="ent-acts">
                  <CompanyPickerPopover person={person} companies={companies} trigger={<button type="button" className="md-link">{company ? "Change" : "Set company"}</button>} />
                  <MergePersonPopover person={person} allPeople={allPeople} trigger={<button type="button" className="md-link">Merge…</button>} />
                </span>
              </div>
              <AliasPills primaryKey={person.key} name={person.name} aliases={personAliasIdentities(person)} surface="person" />
            </div>
          </header>
          <IdentityNoticeBanner personKeys={identityKeys} surface="person" />

          <dl className="ent-stats">
            <div>
              <dt className="eyebrow">Meetings</dt>
              <dd>{stats.meetings}</dd>
            </div>
            <div>
              <dt className="eyebrow">Time met</dt>
              <dd>{stats.timeMet}</dd>
            </div>
            <div>
              <dt className="eyebrow">Last met</dt>
              <dd title={stats.lastMetFull}>{stats.lastMet}</dd>
            </div>
            <div>
              <dt className="eyebrow">First met</dt>
              <dd title={stats.firstMetFull}>{stats.firstMet}</dd>
            </div>
          </dl>

          <PersonMergeSlot suggestion={person.mergeSuggestion} personKey={person.key} personKeys={identityKeys} compact surface="person" />

          {oftenWith.length > 0 && (
            <section className="ent-sec">
              <h2 className="md-h">Often with</h2>
              <div className="often-pills">
                {oftenWith.map((co) => (
                  <button
                    key={co.key}
                    type="button"
                    className="md-pill"
                    data-ctx="person"
                    data-ctx-id={co.key}
                    title={co.email ?? undefined}
                    onClick={() => onOpenPerson(co.key)}
                  >
                    <PersonFace
                      className="face md-face"
                      name={co.name}
                      email={co.email}
                      aliasEmails={co.emails}
                      seed={co.key}
                      companyDomain={co.companyId ? companyDomainById.get(co.companyId) : undefined}
                      letters={2}
                    />
                    <span className="md-pill-n">{co.name}</span>
                  </button>
                ))}
              </div>
            </section>
          )}

          <MeetingTimeline
            title={person.name}
            meetings={personMeetings}
            folders={folders}
            selfEmails={selfEmails}
            rowMenuSpec={rowMenuSpec}
            onOpenMeeting={onOpenMeeting}
            showNextFor={person.name}
            emptyMessage={`No meetings with ${person.name} yet. They'll show up here after your first call.`}
          />
        </div>
      </div>
    </section>
  );
}

/** Batch triage view for unfiled meetings from the last 30 days.
 *  Supports j/k navigation and `y` to accept the top project suggestion. */
export function UnfiledScreen({
  meetings,
  folders,
  templates,
  selfEmails,
  rowMenuSpec,
  onBack,
  onOpenMeeting,
  onNewProjectForItem,
}: {
  meetings: FeedItem[];
  folders: FolderSummary[];
  templates: ProjectTemplateSummary[];
  selfEmails: Set<string>;
  rowMenuSpec: (item: FeedItem) => MenuSpec;
  onBack: () => void;
  onOpenMeeting: (id: string, tab: "notes" | "transcript", query?: string) => void;
  onNewProjectForItem: (item: FeedItem) => void;
}) {
  return (
    <section className="md-shell">
      <div className="md-scroll">
        <div className="col md-page">
          <div className="md-top">
            <button type="button" className="scr-back" onClick={onBack}>
              <Icons.back />Home
            </button>
          </div>
          <header className="ent-head no-mark">
            <div className="ent-head-w">
              <h1 className="ent-title">Unfiled meetings</h1>
              <div className="ent-sub">
                <span>Last 30 days · press j/k to move, y to accept suggestion</span>
              </div>
            </div>
          </header>

          <MeetingTimeline
            title="unfiled"
            meetings={meetings}
            folders={folders}
            selfEmails={selfEmails}
            rowMenuSpec={rowMenuSpec}
            onOpenMeeting={onOpenMeeting}
            inlineTriage
            templates={templates}
            onNewProjectForItem={onNewProjectForItem}
            emptyMessage="All recent meetings are organized into projects."
          />
        </div>
      </div>
    </section>
  );
}

/** What files meetings here: company names first, else a rule count, else null. */
function filingRulesLabel(attributed: CompanySummary[], ruleCount: number): string | null {
  if (attributed.length > 0) {
    const names = attributed.slice(0, 2).map((c) => c.name).join(", ");
    return `auto-files ${names}${attributed.length > 2 ? ` +${attributed.length - 2}` : ""}`;
  }
  if (ruleCount > 0) return `${ruleCount} filing ${ruleCount === 1 ? "rule" : "rules"}`;
  return null;
}

/** The one line under a project's name: how many meetings, the last one, what files them here. */
function ProjectMeta({
  meetings,
  attributed,
  ruleCount,
  onOpenRules,
}: {
  meetings: FeedItem[];
  attributed: CompanySummary[];
  ruleCount: number;
  onOpenRules: () => void;
}) {
  const stats = useMemo(() => computeEntityStats(meetings), [meetings]);
  // Mid-sentence, so "Today" and "Yesterday" drop their capital; dates keep theirs.
  const lastMet = stats.lastMet.replace(/^(Today|Yesterday)$/, (word) => word.toLowerCase());
  const rulesLabel = filingRulesLabel(attributed, ruleCount);
  return (
    <div className="ent-sub proj-meta">
      <span>
        {meetings.length} {meetings.length === 1 ? "meeting" : "meetings"}
      </span>
      {meetings.length > 0 && (
        <>
          <span className="md-sep" aria-hidden="true">·</span>
          <span title={stats.lastMetFull}>last met {lastMet}</span>
        </>
      )}
      <span className="md-sep" aria-hidden="true">·</span>
      <button
        type="button"
        className={"md-link " + (rulesLabel ? "proj-rules-link" : "ent-acts")}
        title={attributed.map((c) => c.name).join(", ") || undefined}
        onClick={onOpenRules}
      >
        {rulesLabel ?? "Filing rules"}
      </button>
    </div>
  );
}

/** Meetings-only aggregated view for a Project folder: directly filed meetings
 *  plus all historical meetings of attributed companies and filing rules, each labeled by company. */
export function ProjectScreen({
  folder,
  folders,
  rules,
  companies,
  sidebarCompanies,
  items,
  selfEmails,
  ownDomains,
  headerMenu,
  rowMenuSpec,
  onBack,
  onOpenMeeting,
  onOpenRules,
  onError,
}: {
  folder: FolderSummary;
  folders: FolderSummary[];
  rules: FilingRuleDTO[];
  companies: CompanySummary[];
  sidebarCompanies?: CompanySummary[];
  items: FeedItem[];
  selfEmails: Set<string>;
  ownDomains?: string[];
  headerMenu: MenuSpec;
  rowMenuSpec: (item: FeedItem) => MenuSpec;
  onBack: () => void;
  onOpenMeeting: (id: string, tab: "notes" | "transcript", query?: string) => void;
  onOpenRules: () => void;
  onError?: (message: string) => void;
}) {
  const visibleCompanies = sidebarCompanies ?? companies;
  const projectMeetings = useMemo(
    () => getProjectMeetings({ folderId: folder.id, items, rules, companies, selfEmails }),
    [folder.id, items, rules, companies, selfEmails]
  );
  const grouped = useMemo(
    () => groupCompaniesByProject(visibleCompanies, rules, folders),
    [visibleCompanies, rules, folders]
  );
  const attributed = grouped.byFolderId.get(folder.id) ?? [];
  const ruleCount = useMemo(() => rules.filter((r) => r.folderId === folder.id).length, [rules, folder.id]);
  return (
    <section className="md-shell">
      <div className="md-scroll">
        <div className="col md-page">
          <div className="md-top">
            <button type="button" className="scr-back" onClick={onBack}>
              <Icons.back />Home
            </button>
            <span className="md-acts">
              <MenuSpecButton spec={headerMenu} triggerClassName="md-ia" ariaLabel={`${folder.name} options`} />
            </span>
          </div>

          <header className="ent-head">
            <div className="ent-mark">
              {supportsProjectEmoji() ? (
                <FolderEmojiButton
                  className="h1-co tile ent-folder-mark"
                  size="lg"
                  value={folder.emoji}
                  label={`Change icon for ${folder.name}`}
                  tip="Change emoji"
                  onChange={async (nextEmoji) => {
                    try {
                      await call("org.renameFolder", { folderId: folder.id, name: folder.name, emoji: nextEmoji });
                    } catch (err) {
                      onError?.(err instanceof Error ? err.message : String(err));
                      throw err;
                    }
                  }}
                />
              ) : (
                <span className="h1-co tile ent-folder-mark">
                  <FolderGlyph emoji={folder.emoji} size="lg" />
                </span>
              )}
            </div>
            <div className="ent-head-w">
              <h1 className="ent-title">{folder.name}</h1>
              <ProjectMeta meetings={projectMeetings} attributed={attributed} ruleCount={ruleCount} onOpenRules={onOpenRules} />
            </div>
          </header>

          <SectionWelcome section="folders" />

          <MeetingTimeline
            title={folder.name}
            meetings={projectMeetings}
            folders={folders}
            companies={companies}
            selfEmails={selfEmails}
            ownDomains={ownDomains}
            hideHeading
            filterMode="company"
            rowBadgeMode="company"
            rowMenuSpec={rowMenuSpec}
            onOpenMeeting={onOpenMeeting}
            emptyMessage="No meetings here yet. Drag a meeting or a company onto this project in the sidebar, or choose Filing Rules… from the ⋯ menu."
          />
        </div>
      </div>
    </section>
  );
}
