// Pure helpers for where a meeting lives and which tags it could get. No React,
// no bridge calls: the Organize popover, the meeting rows, the meeting page and
// the mock bridge all share these, and Vitest covers them directly.
//
// Swift stays the source of truth: `companies` mirrors the sidebar's Companies
// (an automatic folder per external attendee domain), `folder` is the meeting's
// one manual or built-in folder, and the tag rules mirror
// OrganizationSuggester.topicAutoTagRules so a preview here matches what
// org.autoTag would add from the same words.

import type { CompanySummary, FeedItem, FilingRuleDTO, FolderSummary, Suggestion } from "./bridge";

export interface MeetingDestination {
  /** Automatic company folders, most attendees in this meeting first (then name). */
  companies: CompanySummary[];
  /** The manual or built-in folder the meeting is filed in. */
  folder: FolderSummary | null;
  /** The best existing folder to file it in, only while it is unfiled. */
  suggestion: Suggestion | null;
}

type DestinationItem = Pick<FeedItem, "people" | "folderIds" | "suggestions" | "companyIds">;

function domainOf(email: string | null | undefined): string | null {
  if (!email) return null;
  const at = email.lastIndexOf("@");
  if (at < 0) return null;
  const d = email.slice(at + 1).trim().toLowerCase();
  return d || null;
}

function buildCompanyLookup(companies: readonly CompanySummary[]): Map<string, CompanySummary> {
  const map = new Map<string, CompanySummary>();
  for (const c of companies) {
    const cid = c.id?.trim().toLowerCase();
    if (cid && !map.has(cid)) map.set(cid, c);
    if (c.domain) {
      const implicit = `co_dom_${c.domain.toLowerCase()}`;
      if (!map.has(implicit)) map.set(implicit, c);
    }
  }
  for (const c of companies) {
    if (c.domain) {
      const bare = c.domain.toLowerCase();
      if (!map.has(bare)) map.set(bare, c);
    }
  }
  return map;
}

/** Where a meeting goes: its automatic company folders, its folder, and (unfiled) a suggested folder. */
export function meetingDestination(
  item: DestinationItem | null | undefined,
  folders: readonly FolderSummary[],
  companies: readonly CompanySummary[],
): MeetingDestination {
  if (!item) return { companies: [], folder: null, suggestion: null };

  let matched: CompanySummary[];
  if (item.companyIds !== undefined) {
    const byId = buildCompanyLookup(companies);
    const seen = new Set<string>();
    matched = [];
    for (const rawId of item.companyIds) {
      const c = byId.get(rawId.trim().toLowerCase());
      if (!c) continue;
      const canonical = (c.id || (c.domain ? `co_dom_${c.domain}` : c.name)).toLowerCase();
      if (seen.has(canonical)) continue;
      seen.add(canonical);
      matched.push(c);
    }
  } else {
    // Fallback for fixtures/items that don't include Swift's resolved `companyIds`.
    const byDomain = new Map<string, CompanySummary>();
    for (const c of companies) {
      if (c.domain && !byDomain.has(c.domain.toLowerCase())) byDomain.set(c.domain.toLowerCase(), c);
      for (const d of c.domains ?? []) {
        const key = d.toLowerCase();
        if (!byDomain.has(key)) byDomain.set(key, c);
      }
    }
    const counts = new Map<CompanySummary, number>();
    for (const p of item.people ?? []) {
      const d = domainOf(p.email);
      const c = d ? byDomain.get(d) : undefined;
      if (c) counts.set(c, (counts.get(c) ?? 0) + 1);
    }
    matched = [...counts]
      // Same order as Swift's MeetingAutoFiler: most people in the meeting, then the name.
      .sort((a, b) => b[1] - a[1] || a[0].name.localeCompare(b[0].name))
      .map((x) => x[0]);
  }

  const folderId = item.folderIds?.[0];
  const folder = folderId ? folders.find((f) => f.id === folderId) ?? null : null;
  const suggestion = folderId
    ? null
    : item.suggestions?.find((s) => s.kind === "folder" && !!s.folderID && folders.some((f) => f.id === s.folderID)) ?? null;

  return { companies: matched, folder, suggestion };
}

/** One short line for where a meeting goes, or null when it goes nowhere yet. */
export function formatAutoFolderSummary(dest: MeetingDestination): string | null {
  const names = dest.companies.map((c) => c.name);
  if (names.length === 1) return `Auto folder: ${names[0]}`;
  if (names.length === 2) return `Auto folders: ${names[0]}, ${names[1]}`;
  if (names.length > 2) return `Auto folders: ${names[0]}, ${names[1]} +${names.length - 2}`;
  if (dest.folder) return `Folder: ${dest.folder.name}`;
  if (dest.suggestion) return `Suggested folder: ${dest.suggestion.name}`;
  return null;
}

/** What the last right-click auto-tag did, shown briefly in the tag button's tooltip. */
export type AutoTagFeedback =
  | { kind: "added"; tags: string[]; seq?: number }
  | { kind: "none"; seq?: number }
  | { kind: "error"; seq?: number };

export const hashTags = (tags: readonly string[]) => tags.map((t) => `#${t}`).join(", ");

/** The tag button's instant tooltip: where the meeting goes, and what click and right-click do. */
export function meetingTagTip(dest: MeetingDestination, feedback: AutoTagFeedback | null = null): string {
  const where = formatAutoFolderSummary(dest);
  const suffix = where ? ` · ${where}` : "";
  if (feedback?.kind === "added" && feedback.tags.length) return `Added ${hashTags(feedback.tags)}${suffix}`;
  if (feedback?.kind === "added" || feedback?.kind === "none") return `No new tags found${suffix}`;
  if (feedback?.kind === "error") return `Couldn’t auto-tag${suffix}`;
  return `${where ?? "No auto folder"} · Click to organize · Right-click to auto-tag`;
}

// ── tags ────────────────────────────────────────────────────────────────────

/** Matches Swift's `TagStore.setTags` 40-character cap (grapheme clusters). */
export const MAX_TAG_LENGTH = 40;

const graphemeSegmenter = typeof Intl !== "undefined" && "Segmenter" in Intl
  ? new Intl.Segmenter(undefined, { granularity: "grapheme" })
  : null;

/** Counts Unicode extended grapheme clusters, matching Swift's `String.count`. */
export function graphemeCount(s: string): number {
  if (graphemeSegmenter) {
    let n = 0;
    for (const _ of graphemeSegmenter.segment(s)) n += 1;
    return n;
  }
  return Array.from(s).length;
}

/** "#  Q4 planning " → "Q4 planning": no leading #, single spaces. Empty when nothing is left. */
export function normalizeTag(raw: string): string {
  return raw.trim().replace(/^#+/, "").trim().replace(/\s+/g, " ");
}

export function validateTag(raw: string): { ok: true; tag: string } | { ok: false; reason: "empty" | "tooLong" } {
  const tag = normalizeTag(raw);
  if (!tag) return { ok: false, reason: "empty" };
  if (graphemeCount(tag) > MAX_TAG_LENGTH) return { ok: false, reason: "tooLong" };
  return { ok: true, tag };
}

/** Existing tags, then incoming ones that aren't there yet (case-insensitive), normalised and within Swift's length limit. */
export function mergeTagLists(existing: readonly string[], incoming: readonly string[]): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const raw of existing) {
    const tag = normalizeTag(raw);
    const key = tag.toLowerCase();
    if (!tag || seen.has(key)) continue;
    seen.add(key);
    out.push(tag);
  }
  for (const raw of incoming) {
    const v = validateTag(raw);
    if (!v.ok) continue;
    const key = v.tag.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(v.tag);
  }
  return out;
}

/** Tags in `after` that weren't in `before` (case-insensitive), in `after`'s order. */
export function diffAddedTags(before: readonly string[], after: readonly string[]): string[] {
  const had = new Set(before.map((t) => normalizeTag(t).toLowerCase()));
  const out: string[] = [];
  for (const t of after) {
    const key = normalizeTag(t).toLowerCase();
    if (!key || had.has(key)) continue;
    had.add(key);
    out.push(t);
  }
  return out;
}

/** Mirrors OrganizationSuggester.topicAutoTagRules (same order, same keywords). */
export const TOPIC_TAG_RULES: readonly (readonly [tag: string, keywords: readonly string[]])[] = [
  ["bug", ["bug", "bugs", "crash", "crashes", "regression", "broken", "hotfix", "stacktrace", "exception", "rollback", "debug"]],
  ["pricing", ["pricing", "price", "invoice", "billing", "subscription", "arr", "mrr", "discount", "budget", "revenue"]],
  ["hiring", ["hiring", "hire", "candidate", "interview", "recruiting", "recruiter", "resume", "headcount", "onboarding"]],
  ["design", ["design", "figma", "mockup", "wireframe", "prototype", "typography", "layout", "ux", "ui", "brand", "canvas"]],
  ["standup", ["standup", "stand-up", "daily", "blocker", "blockers", "sprint", "retro", "retrospective", "scrum"]],
  ["roadmap", ["roadmap", "milestone", "milestones", "quarter", "q1", "q2", "q3", "q4", "priority", "priorities", "strategy", "okr", "okrs", "planning"]],
  ["legal", ["legal", "contract", "nda", "msa", "dpa", "compliance", "gdpr", "hipaa", "soc2", "terms", "privacy", "attorney", "lawyer"]],
  ["release", ["release", "ship", "shipping", "launch", "deploy", "deployment", "beta", "rollout", "changelog"]],
  ["investor", ["investor", "investors", "fundraise", "fundraising", "pitch", "board"]],
  ["customer", ["customer", "customers", "client", "clients", "prospect", "demo", "churn", "renewal", "enterprise"]],
];

/** Every topic tag whose keywords appear in the text, in rule order (Swift's word rules: letters, digits and "-"). */
export function topicTags(title: string, text: string): string[] {
  const combined = `${title} ${text}`.toLowerCase();
  const words = new Set(combined.split(/[^\p{L}\p{N}-]+/u).filter(Boolean));
  if (!words.size) return [];
  return TOPIC_TAG_RULES
    .filter(([, keywords]) => keywords.some((kw) => (kw.includes(" ") ? combined.includes(kw) : words.has(kw))))
    .map(([tag]) => tag);
}

/** Up to `limit` topic tags for a meeting that it doesn't have yet (case-insensitive). */
export function suggestMeetingTags(title: string, text: string, existingTags: readonly string[] = [], limit = 3): string[] {
  const have = new Set(existingTags.map((t) => normalizeTag(t).toLowerCase()));
  return topicTags(title, text).filter((t) => !have.has(t)).slice(0, limit);
}

// ── serialized tag mutations per item ───────────────────────────────────────

type TagListener = (tags: string[]) => void;

interface PendingTransform {
  id: number;
  fn: (tags: string[]) => string[];
}

interface ItemTagState {
  queue: Promise<void>;
  pending: number;
  /** True after a local write has succeeded until an authoritative snapshot reconciles it. */
  dirty: boolean;
  /** Generation of the last confirmed write; snapshots started before this gen are stale. */
  confirmedGen: number;
  confirmed: string[];
  optimistic: string[];
  pendingTransforms: PendingTransform[];
  listeners: Set<TagListener>;
}

const itemTagStates = new Map<string, ItemTagState>();
let nextTransformId = 1;
let mutationGen = 0;

function sameTags(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((t, i) => t === b[i]);
}

function recompute(confirmed: readonly string[], transforms: readonly PendingTransform[]): string[] {
  let cur = [...confirmed];
  for (const tr of transforms) cur = tr.fn(cur);
  return cur;
}

function getOrCreateState(itemId: string, baseTags: readonly string[]): ItemTagState {
  let st = itemTagStates.get(itemId);
  if (!st) {
    const copy = [...baseTags];
    st = {
      queue: Promise.resolve(),
      pending: 0,
      dirty: false,
      confirmedGen: 0,
      confirmed: copy,
      optimistic: copy,
      pendingTransforms: [],
      listeners: new Set(),
    };
    itemTagStates.set(itemId, st);
  } else if (st.pending === 0 && !st.dirty) {
    const copy = [...baseTags];
    st.confirmed = copy;
    st.optimistic = copy;
  }
  return st;
}

function notify(st: ItemTagState) {
  const snapshot = [...st.optimistic];
  st.listeners.forEach((fn) => fn(snapshot));
}

function maybeCleanup(itemId: string, st: ItemTagState) {
  if (st.pending === 0 && !st.dirty && st.listeners.size === 0) itemTagStates.delete(itemId);
}

/** Monotonic generation bumped whenever a tag write or auto-tag commits. Capture before
 *  fetching `home.snapshot` and pass to `reconcileSnapshotTags` when the snapshot lands. */
export function currentTagMutationGen(): number {
  return mutationGen;
}

/** True while any tag or auto-tag write is still in flight for `itemId`. */
export function hasPendingTagEdits(itemId: string): boolean {
  return (itemTagStates.get(itemId)?.pending ?? 0) > 0;
}

/** Returns the latest optimistic/confirmed tags for `itemId` when pending or awaiting snapshot
 *  reconciliation, otherwise falls back to `baseTags`. */
export function getItemTags(itemId: string, baseTags: readonly string[]): string[] {
  const st = itemTagStates.get(itemId);
  if (st && (st.pending > 0 || st.dirty)) return [...st.optimistic];
  return [...baseTags];
}

/** Reconciles an item's local tag cache with an authoritative snapshot array fetched at `startedAtGen`.
 *  Ignores snapshots while edits are in flight or snapshots that started before the latest confirmed write. */
export function reconcileItemTags(itemId: string, snapshotTags: readonly string[], startedAtGen: number): string[] {
  const st = itemTagStates.get(itemId);
  if (!st) return [...snapshotTags];
  if (st.pending > 0 || (st.dirty && startedAtGen < st.confirmedGen)) return [...st.optimistic];
  const copy = [...snapshotTags];
  st.dirty = false;
  st.confirmed = copy;
  st.optimistic = copy;
  notify(st);
  maybeCleanup(itemId, st);
  return copy;
}

/** Reconciles every tracked item against a freshly loaded `home.snapshot`. */
export function reconcileSnapshotTags(items: readonly Pick<FeedItem, "id" | "tags">[], startedAtGen: number) {
  if (itemTagStates.size === 0) return;
  const byId = new Map(items.map((it) => [it.id, it.tags ?? []] as const));
  for (const [itemId, st] of [...itemTagStates]) {
    const tags = byId.get(itemId);
    if (tags !== undefined) {
      reconcileItemTags(itemId, tags, startedAtGen);
    } else if (st.pending === 0 && startedAtGen >= st.confirmedGen) {
      st.dirty = false;
      maybeCleanup(itemId, st);
    }
  }
}

/** Subscribe to optimistic/confirmed tag updates for an item (shared across detail strip, popover, and dialog). */
export function subscribeItemTags(itemId: string, listener: TagListener): () => void {
  let st = itemTagStates.get(itemId);
  if (!st) {
    st = {
      queue: Promise.resolve(),
      pending: 0,
      dirty: false,
      confirmedGen: 0,
      confirmed: [],
      optimistic: [],
      pendingTransforms: [],
      listeners: new Set(),
    };
    itemTagStates.set(itemId, st);
  }
  st.listeners.add(listener);
  return () => {
    st!.listeners.delete(listener);
    maybeCleanup(itemId, st!);
  };
}

/** Serializes a tag replacement edit for `itemId`. Rapid clicks and sequential edits before the
 *  snapshot refreshes chain onto the latest confirmed tag set so an earlier write can never be
 *  clobbered, and a failed write rolls back cleanly without discarding later edits. */
export function enqueueTagEdit(
  itemId: string,
  baseTags: readonly string[],
  transform: (current: string[]) => string[],
  write: (next: string[]) => Promise<unknown>,
): Promise<{ ok: true; tags: string[]; changed: boolean } | { ok: false; tags: string[]; error: unknown }> {
  const st = getOrCreateState(itemId, baseTags);
  const preview = transform([...st.optimistic]);
  if (sameTags(st.optimistic, preview)) {
    return Promise.resolve({ ok: true, tags: [...st.optimistic], changed: false });
  }

  const tr: PendingTransform = { id: nextTransformId++, fn: transform };
  st.pending += 1;
  st.pendingTransforms.push(tr);
  st.optimistic = preview;
  notify(st);

  let resolveResult!: (r: { ok: true; tags: string[]; changed: boolean } | { ok: false; tags: string[]; error: unknown }) => void;
  const resultPromise = new Promise<{ ok: true; tags: string[]; changed: boolean } | { ok: false; tags: string[]; error: unknown }>((r) => {
    resolveResult = r;
  });

  st.queue = st.queue.then(async () => {
    const next = transform([...st.confirmed]);
    try {
      if (!sameTags(st.confirmed, next)) {
        await write(next);
        st.confirmed = [...next];
        st.dirty = true;
        st.confirmedGen = ++mutationGen;
      }
      st.pendingTransforms = st.pendingTransforms.filter((x) => x.id !== tr.id);
      st.optimistic = recompute(st.confirmed, st.pendingTransforms);
      st.pending -= 1;
      notify(st);
      maybeCleanup(itemId, st);
      resolveResult({ ok: true, tags: [...st.confirmed], changed: true });
    } catch (error) {
      st.pendingTransforms = st.pendingTransforms.filter((x) => x.id !== tr.id);
      st.optimistic = recompute(st.confirmed, st.pendingTransforms);
      st.pending -= 1;
      notify(st);
      maybeCleanup(itemId, st);
      resolveResult({ ok: false, tags: [...st.optimistic], error });
    }
  });

  return resultPromise;
}

/** Serializes `org.autoTag` behind any in-flight `org.setTags` edits for the same meeting. */
export function enqueueAutoTag(
  itemId: string,
  baseTags: readonly string[],
  run: () => Promise<{ ok: boolean; tags: string[] } | null | undefined>,
): Promise<{ ok: true; tags: string[]; added: string[] } | { ok: false; tags: string[]; error?: unknown }> {
  const st = getOrCreateState(itemId, baseTags);
  st.pending += 1;

  let resolveResult!: (r: { ok: true; tags: string[]; added: string[] } | { ok: false; tags: string[]; error?: unknown }) => void;
  const resultPromise = new Promise<{ ok: true; tags: string[]; added: string[] } | { ok: false; tags: string[]; error?: unknown }>((r) => {
    resolveResult = r;
  });

  st.queue = st.queue.then(async () => {
    const before = [...st.confirmed];
    try {
      const res = await run();
      if (!res?.ok) {
        st.pending -= 1;
        maybeCleanup(itemId, st);
        resolveResult({ ok: false, tags: [...st.optimistic] });
        return;
      }
      const added = diffAddedTags(before, res.tags);
      st.confirmed = [...res.tags];
      st.dirty = true;
      st.confirmedGen = ++mutationGen;
      st.optimistic = recompute(st.confirmed, st.pendingTransforms);
      st.pending -= 1;
      notify(st);
      maybeCleanup(itemId, st);
      resolveResult({ ok: true, tags: [...res.tags], added });
    } catch (error) {
      st.pending -= 1;
      maybeCleanup(itemId, st);
      resolveResult({ ok: false, tags: [...st.optimistic], error });
    }
  });

  return resultPromise;
}

/** Test-only helper to clear queued state between unit tests. */
export function resetTagQueue() {
  itemTagStates.clear();
  mutationGen = 0;
}

export const LARGE_IMPACT_THRESHOLD = 5;

export function personRuleKey(p: { name?: string | null; email?: string | null }): string {
  const email = p.email?.trim().toLowerCase();
  if (email) return email;
  const name = p.name?.trim().toLowerCase();
  return name || "";
}

export function canonicalCompanyId(company: Pick<CompanySummary, "id" | "domain">): string {
  const id = company.id?.trim();
  if (id) return id;
  const dom = company.domain?.trim().toLowerCase() ?? "";
  return dom ? `co_dom_${dom}` : "";
}

function normalizedBareCompanyKey(raw: string): string {
  const lower = raw.trim().toLowerCase();
  return lower.startsWith("co_dom_") ? lower.slice("co_dom_".length) : lower;
}

export function companyMatchesRuleValue(
  company: Pick<CompanySummary, "id" | "domain" | "domains">,
  rawValue: string,
): boolean {
  const ruleVal = rawValue.trim().toLowerCase();
  if (!ruleVal) return false;
  const cid = canonicalCompanyId(company).toLowerCase();
  if (cid && ruleVal === cid) return true;
  const candidates = new Set<string>();
  const addDomainCandidates = (rawDom?: string) => {
    const dom = rawDom?.trim().toLowerCase();
    if (!dom) return;
    candidates.add(dom);
    candidates.add(`co_dom_${dom}`);
  };
  addDomainCandidates(company.domain);
  for (const d of company.domains ?? []) addDomainCandidates(d);
  if (candidates.has(ruleVal)) return true;
  const ruleBare = normalizedBareCompanyKey(ruleVal);
  if (cid && !cid.startsWith("co_custom_") && normalizedBareCompanyKey(cid) === ruleBare) {
    return true;
  }
  return false;
}

export function findCompanyProjectRule(
  company: Pick<CompanySummary, "id" | "domain" | "domains">,
  rules: readonly FilingRuleDTO[],
  liveFolderIds?: ReadonlySet<string>,
): FilingRuleDTO | null {
  for (const r of rules) {
    if (r.kind !== "company") continue;
    if (liveFolderIds && !liveFolderIds.has(r.folderId)) continue;
    if (companyMatchesRuleValue(company, r.value)) return r;
  }
  return null;
}

export function groupCompaniesByProject(
  companies: readonly CompanySummary[],
  rules: readonly FilingRuleDTO[],
  folders: readonly FolderSummary[],
): { byFolderId: Map<string, CompanySummary[]>; ungrouped: CompanySummary[] } {
  const liveFolderIds = new Set(folders.map((f) => f.id));
  const byFolderId = new Map<string, CompanySummary[]>();
  const ungrouped: CompanySummary[] = [];
  for (const co of companies) {
    const rule = findCompanyProjectRule(co, rules, liveFolderIds);
    if (rule) {
      const bucket = byFolderId.get(rule.folderId);
      if (bucket) bucket.push(co);
      else byFolderId.set(rule.folderId, [co]);
    } else {
      ungrouped.push(co);
    }
  }
  return { byFolderId, ungrouped };
}

export interface CompanyProjectDropImpact {
  companyId: string;
  targetFolderId: string;
  previousFolderId: string | null;
  unfiledCount: number;
  ruleMovedCount: number;
  totalAffectedCount: number;
  keptManualCount: number;
  keptPersonRuleCount: number;
  alreadyInTargetCount: number;
  totalCompanyMeetings: number;
  isLargeImpact: boolean;
}

export function computeCompanyProjectDropImpact({
  company,
  targetFolderId,
  items,
  rules,
  folders,
}: {
  company: Pick<CompanySummary, "id" | "domain" | "domains">;
  targetFolderId: string;
  items: readonly FeedItem[];
  rules: readonly FilingRuleDTO[];
  folders: readonly FolderSummary[];
}): CompanyProjectDropImpact {
  const companyId = canonicalCompanyId(company);
  const liveFolderIds = new Set(folders.map((f) => f.id));
  const previousRule = findCompanyProjectRule(company, rules, liveFolderIds);
  const previousFolderId = previousRule?.folderId ?? null;

  const companyDomainsSet = new Set<string>();
  if (company.domain) companyDomainsSet.add(company.domain.trim().toLowerCase());
  for (const d of company.domains ?? []) {
    const clean = d.trim().toLowerCase();
    if (clean) companyDomainsSet.add(clean);
  }

  const conflictingPersonValues = new Set<string>();
  for (const r of rules) {
    if (r.kind === "person" && liveFolderIds.has(r.folderId) && r.folderId !== targetFolderId) {
      const clean = r.value.trim().toLowerCase();
      if (clean) conflictingPersonValues.add(clean);
    }
  }

  let unfiledCount = 0;
  let ruleMovedCount = 0;
  let keptManualCount = 0;
  let keptPersonRuleCount = 0;
  let alreadyInTargetCount = 0;
  let totalCompanyMeetings = 0;

  for (const it of items) {
    if (it.kind !== "meeting") continue;
    const itemCompanyIds = it.companyIds ?? [];
    const matchesCompany =
      itemCompanyIds.length > 0
        ? itemCompanyIds.some((cid) => companyMatchesRuleValue(company, cid))
        : (it.people ?? []).some((p) => {
            const dom = p.email?.split("@")[1]?.trim().toLowerCase();
            return !!dom && companyDomainsSet.has(dom);
          });
    if (!matchesCompany) continue;

    totalCompanyMeetings += 1;
    const currentFolderId = (it.folderIds ?? []).find((fid) => liveFolderIds.has(fid)) ?? null;

    if (currentFolderId === targetFolderId) {
      alreadyInTargetCount += 1;
      continue;
    }

    const hasConflictingPersonRule =
      conflictingPersonValues.size > 0 &&
      (it.people ?? []).some((p) => {
        const key = personRuleKey(p);
        return !!key && conflictingPersonValues.has(key);
      });
    if (hasConflictingPersonRule) {
      keptPersonRuleCount += 1;
      continue;
    }

    if (currentFolderId === null) {
      unfiledCount += 1;
    } else if (previousFolderId !== null && currentFolderId === previousFolderId && it.filedReason === "rule") {
      ruleMovedCount += 1;
    } else {
      keptManualCount += 1;
    }
  }

  const totalAffectedCount = unfiledCount + ruleMovedCount;
  return {
    companyId,
    targetFolderId,
    previousFolderId,
    unfiledCount,
    ruleMovedCount,
    totalAffectedCount,
    keptManualCount,
    keptPersonRuleCount,
    alreadyInTargetCount,
    totalCompanyMeetings,
    isLargeImpact: totalAffectedCount >= LARGE_IMPACT_THRESHOLD,
  };
}

/** All meetings belonging to a project folder: directly filed meetings plus
 *  all historical meetings matching the project's filing rules (e.g. attributed companies). */
export function getProjectMeetings({
  folderId,
  items,
  rules,
  companies,
  selfEmails,
}: {
  folderId: string;
  items: readonly FeedItem[];
  rules: readonly FilingRuleDTO[];
  companies: readonly CompanySummary[];
  selfEmails?: ReadonlySet<string>;
}): FeedItem[] {
  const folderRules = rules.filter((r) => r.folderId === folderId);
  const targetCompanyIdentifiers = new Set<string>();
  const targetCompanyDomains = new Set<string>();
  const targetPersonKeys = new Set<string>();
  const targetSeriesIds = new Set<string>();
  const titleNeedles: string[] = [];

  for (const r of folderRules) {
    const raw = r.value.trim();
    if (!raw) continue;
    const lower = raw.toLowerCase();
    switch (r.kind) {
      case "company": {
        targetCompanyIdentifiers.add(lower);
        if (lower.startsWith("co_dom_")) {
          const bare = lower.slice("co_dom_".length);
          if (bare) {
            targetCompanyIdentifiers.add(bare);
            targetCompanyDomains.add(bare);
          }
        } else if (lower.includes(".") && !lower.startsWith("co_")) {
          targetCompanyIdentifiers.add(`co_dom_${lower}`);
          targetCompanyDomains.add(lower);
        }
        for (const co of companies) {
          if (!companyMatchesRuleValue(co, r.value)) continue;
          const cid = canonicalCompanyId(co).toLowerCase();
          if (cid) targetCompanyIdentifiers.add(cid);
          for (const rawDom of [co.domain, ...(co.domains ?? [])]) {
            const dom = rawDom?.trim().toLowerCase();
            if (!dom) continue;
            targetCompanyDomains.add(dom);
            targetCompanyIdentifiers.add(dom);
            targetCompanyIdentifiers.add(`co_dom_${dom}`);
          }
        }
        break;
      }
      case "person":
        targetPersonKeys.add(lower);
        break;
      case "series":
        targetSeriesIds.add(lower);
        break;
      case "titleContains":
        titleNeedles.push(lower);
        break;
    }
  }

  return items.filter((it) => {
    if (it.kind !== "meeting") return false;
    if ((it.folderIds ?? []).includes(folderId)) return true;

    if (targetCompanyIdentifiers.size > 0) {
      if (it.companyIds !== undefined) {
        for (const rawCid of it.companyIds) {
          const cidLower = rawCid.trim().toLowerCase();
          if (!cidLower) continue;
          if (targetCompanyIdentifiers.has(cidLower)) return true;
          if (!cidLower.startsWith("co_custom_")) {
            const bare = normalizedBareCompanyKey(cidLower);
            if (bare && targetCompanyIdentifiers.has(bare)) return true;
          }
        }
      } else {
        for (const p of it.people ?? []) {
          const emailLower = p.email?.trim().toLowerCase();
          if (emailLower && selfEmails?.has(emailLower)) continue;
          const dom = domainOf(p.email);
          if (dom && targetCompanyDomains.has(dom)) return true;
        }
      }
    }

    if (targetPersonKeys.size > 0) {
      for (const p of it.people ?? []) {
        const key = personRuleKey(p);
        if (key && targetPersonKeys.has(key)) return true;
        const emailLower = p.email?.trim().toLowerCase();
        if (emailLower && targetPersonKeys.has(emailLower)) return true;
      }
    }

    if (targetSeriesIds.size > 0) {
      const series = it.calendarEventID?.trim().toLowerCase();
      if (series && targetSeriesIds.has(series)) return true;
    }

    if (titleNeedles.length > 0 && it.title) {
      const titleLower = it.title.toLowerCase();
      if (titleNeedles.some((needle) => titleLower.includes(needle))) return true;
    }

    return false;
  });
}
