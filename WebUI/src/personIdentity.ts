// Person identity helpers and the shared merge / unmerge notice.
//
// A person can carry several identities once merged: their key, a primary
// email, alias emails and alias keys. Every screen that asks "is this person in
// this meeting?" goes through `personIdentityKeys` + `meetingHasPerson` so a
// merged profile always shows all of its meetings.
//
// Merges and unmerges announce themselves through a tiny external store, so the
// Undo banner survives navigation (merging away the profile you're viewing
// remounts the Person screen) and App / Settings can refresh without new props.

import { useSyncExternalStore } from "react";
import { call, type FeedItem, type HomeSnapshot, type MergePeopleResult, type PersonSummary } from "./bridge";

function list(values: string[] | undefined): string[] {
  return values ? values : [];
}

function norm(value: string | null | undefined): string {
  return value ? value.trim().toLowerCase() : "";
}

/** Every lowercase key or email that identifies `person`. */
export function personIdentityKeys(person: Pick<PersonSummary, "key" | "email" | "emails" | "aliasKeys">): Set<string> {
  const keys = new Set<string>();
  for (const raw of [person.key, person.email, ...list(person.emails), ...list(person.aliasKeys)]) {
    const k = norm(raw);
    if (k) keys.add(k);
  }
  return keys;
}

/** Strips stale merge suggestions from visible and hidden people when Contacts evidence is invalidated. */
export function clearSnapshotMergeSuggestions(snap: HomeSnapshot): HomeSnapshot {
  const strip = (list: PersonSummary[] | undefined) =>
    list?.map((p) => (p.mergeSuggestion ? { ...p, mergeSuggestion: null } : p));
  return {
    ...snap,
    people: strip(snap.people),
    hiddenPeople: strip(snap.hiddenPeople),
  };
}

/** The identity a meeting participant is listed under (email first, then name). */
export function participantKey(p: { name: string | null; email: string | null }): string {
  return norm(p.email) || norm(p.name);
}

function participantName(p: { name: string | null; email: string | null }, fallback: string): string {
  if (p.name) return p.name;
  const local = p.email ? p.email.split("@")[0] : "";
  return local || fallback;
}

/** True when any participant of `item` is one of `keys`. */
export function meetingHasPerson(item: FeedItem, keys: ReadonlySet<string>): boolean {
  return (item.people ?? []).some((p) => {
    const k = participantKey(p);
    return k !== "" && keys.has(k);
  });
}

function keyVariants(raw: string | null | undefined): string[] {
  const k = norm(raw);
  if (!k) return [];
  if (k.includes("@") && !k.startsWith("name:")) return [k];
  const bare = k.startsWith("name:") ? k.slice("name:".length).trim() : k;
  return bare ? [bare, `name:${bare}`] : [];
}

/** Merged identities beyond the primary key and non-alias email, deduped, emails first. */
export function personAliasIdentities(person: Pick<PersonSummary, "key" | "email" | "emails" | "aliasKeys">): string[] {
  const explicitAliases = new Set(list(person.aliasKeys).flatMap(keyVariants));
  const primary = new Set(keyVariants(person.key));
  const primaryEmail = norm(person.email);
  if (primaryEmail && !explicitAliases.has(primaryEmail)) {
    primary.add(primaryEmail);
  }
  const seen = new Set<string>();
  const out: string[] = [];
  for (const raw of [...list(person.emails), ...list(person.aliasKeys)]) {
    const k = norm(raw);
    if (!k || primary.has(k) || seen.has(k)) continue;
    seen.add(k);
    out.push(raw.trim());
  }
  return out.sort((a, b) => Number(!a.includes("@")) - Number(!b.includes("@")));
}

type Participant = { name: string | null; email: string | null };
type OftenWith = {
  key: string;
  name: string;
  email: string | null;
  emails?: string[];
  companyId?: string | null;
  count: number;
};

/** Maps canonical company IDs (`co.id || "co_dom_" + co.domain`) to primary domains for face/mark lookup. */
export function companyDomainsById(companies: readonly { id?: string | null; domain: string }[]): Map<string, string> {
  const byId = new Map<string, string>();
  for (const c of companies) {
    const id = c.id || `co_dom_${c.domain}`;
    if (c.domain) byId.set(id, c.domain);
  }
  return byId;
}

function identityIndex(allPeople: PersonSummary[]): Map<string, PersonSummary> {
  const byIdentity = new Map<string, PersonSummary>();
  for (const s of allPeople) for (const k of personIdentityKeys(s)) if (!byIdentity.has(k)) byIdentity.set(k, s);
  return byIdentity;
}

/** The co-attendee entry for `p`, collapsed onto its merged person; null for self / the target. */
function coAttendee(p: Participant, byIdentity: Map<string, PersonSummary>, targets: ReadonlySet<string>, selfEmails: Set<string>): OftenWith | null {
  if (p.email && selfEmails.has(p.email.toLowerCase())) return null;
  const raw = participantKey(p);
  if (!raw || targets.has(raw)) return null;
  const summary = byIdentity.get(raw);
  if (!summary) return { key: raw, name: participantName(p, raw), email: p.email, count: 1 };
  if (targets.has(summary.key.toLowerCase())) return null;
  return {
    key: summary.key,
    name: summary.name,
    email: summary.email,
    emails: summary.emails,
    companyId: summary.companyId,
    count: 1,
  };
}

/** Top co-attendees across `meetings`, excluding every identity in `personKeys` and self. */
export function findOftenWithPeople(
  personKeys: string | ReadonlySet<string>,
  meetings: FeedItem[],
  allPeople: PersonSummary[],
  selfEmails: Set<string>,
  max = 6
): OftenWith[] {
  const targets = typeof personKeys === "string" ? new Set([personKeys.toLowerCase()]) : personKeys;
  const byIdentity = identityIndex(allPeople);
  const counts = new Map<string, OftenWith>();
  for (const m of meetings) {
    const seen = new Set<string>();
    for (const p of m.people ?? []) {
      const entry = coAttendee(p, byIdentity, targets, selfEmails);
      const id = entry ? entry.key.toLowerCase() : "";
      if (!entry || seen.has(id)) continue;
      seen.add(id);
      const prev = counts.get(id);
      if (prev) prev.count += 1;
      else counts.set(id, entry);
    }
  }
  return [...counts.values()]
    .sort((a, b) => b.count - a.count || a.name.localeCompare(b.name))
    .slice(0, max);
}

export interface CompanyMemberRow {
  key: string;
  name: string;
  email: string | null;
  emails?: string[];
  domain: string | null;
  viaLink: boolean;
  count: number;
}

type RawCompanyMember = {
  key: string;
  name: string;
  email: string | null;
  domain: string | null;
  viaLink?: boolean;
  count: number;
};

function resolveCompanyMemberRow(member: RawCompanyMember, byIdentity: Map<string, PersonSummary>): CompanyMemberRow {
  const byKey = byIdentity.get(member.key.toLowerCase());
  const summary = byKey || (member.email ? byIdentity.get(member.email.toLowerCase()) : undefined);
  return summary
    ? {
        key: summary.key,
        name: summary.name,
        email: summary.email,
        emails: summary.emails,
        domain: summary.domain,
        viaLink: Boolean(member.viaLink),
        count: member.count,
      }
    : {
        key: member.key,
        name: member.name,
        email: member.email,
        domain: member.domain,
        viaLink: Boolean(member.viaLink),
        count: member.count,
      };
}

/** Canonicalizes and deduplicates company members against `people` so alias-represented attendees still show the canonical profile. */
export function resolveCompanyMembers(
  members: readonly RawCompanyMember[] | undefined,
  people: PersonSummary[],
  companyId: string,
): CompanyMemberRow[] {
  let rows: CompanyMemberRow[];
  if (members !== undefined) {
    const idx = identityIndex(people);
    rows = members.map((m) => resolveCompanyMemberRow(m, idx));
  } else {
    rows = people
      .filter((p) => p.companyId === companyId)
      .map((p) => ({
        key: p.key,
        name: p.name,
        email: p.email,
        emails: p.emails,
        domain: p.domain,
        viaLink: Boolean(p.viaLink),
        count: p.count,
      }));
  }
  const deduped = new Map<string, CompanyMemberRow>();
  for (const row of rows) {
    const k = row.key.toLowerCase();
    const prev = deduped.get(k);
    deduped.set(k, prev ? { ...prev, viaLink: prev.viaLink && row.viaLink, count: Math.max(prev.count, row.count) } : row);
  }
  return [...deduped.values()].sort((a, b) => b.count - a.count || a.name.localeCompare(b.name));
}

// ── notice store ────────────────────────────────────────────────────────────

export interface IdentityNotice {
  id: number;
  label: string;
  undo?: () => Promise<void>;
  error?: string | null;
}

export interface IdentityChange {
  primaryKey?: string | null;
  consumedKeys?: string[];
}

const NOTICE_MS = 10_000;
let notice: IdentityNotice | null = null;
let noticeSeq = 0;
let noticeTimer: ReturnType<typeof setTimeout> | null = null;
const noticeListeners = new Set<() => void>();
const changeListeners = new Set<(change: IdentityChange) => void>();

function emitNotice() {
  for (const fn of noticeListeners) fn();
}

function armTimer() {
  if (noticeTimer !== null) clearTimeout(noticeTimer);
  const id = notice?.id;
  noticeTimer = setTimeout(() => {
    if (notice?.id === id) clearIdentityNotice();
  }, NOTICE_MS);
}

export function clearIdentityNotice() {
  if (noticeTimer !== null) clearTimeout(noticeTimer);
  noticeTimer = null;
  if (notice === null) return;
  notice = null;
  emitNotice();
}

/** Shows `next` in every mounted banner and tells listeners people changed. */
export function announceIdentityChange(change: IdentityChange, next: { label: string; undo?: () => Promise<void> } | null) {
  notice = next ? { id: ++noticeSeq, label: next.label, undo: next.undo, error: null } : null;
  if (notice) armTimer();
  emitNotice();
  for (const fn of changeListeners) fn(change);
}

function setNoticeError(id: number, error: string) {
  if (!notice || notice.id !== id) return;
  notice = { ...notice, error };
  armTimer();
  emitNotice();
}

/** Runs the notice's Undo; failures stay visible in the banner. */
export async function runIdentityUndo(target: IdentityNotice): Promise<void> {
  if (!target.undo) return;
  try {
    await target.undo();
  } catch (e) {
    setNoticeError(target.id, e instanceof Error ? e.message : String(e));
  }
}

/** Subscribe to merges, undos and unmerges. Returns the unsubscribe function. */
export function subscribeIdentityChanges(fn: (change: IdentityChange) => void): () => void {
  changeListeners.add(fn);
  return () => {
    changeListeners.delete(fn);
  };
}

function subscribeNotice(fn: () => void) {
  noticeListeners.add(fn);
  return () => {
    noticeListeners.delete(fn);
  };
}

export function useIdentityNotice(): IdentityNotice | null {
  return useSyncExternalStore(subscribeNotice, () => notice, () => null);
}

// ── actions ─────────────────────────────────────────────────────────────────

function errorMessage(e: unknown, fallback: string): string {
  if (e instanceof Error && e.message) return e.message;
  return typeof e === "string" && e ? e : fallback;
}

/** Merges `sourceKeys` into `primaryKey` and posts an Undo notice. Throws on failure. */
export async function mergePeopleWithUndo(
  params: { primaryKey: string; sourceKeys: string[]; rejectedKeys?: string[]; displayName?: string },
  label: string,
): Promise<MergePeopleResult> {
  let result: MergePeopleResult;
  try {
    result = await call("org.mergePeople", params);
  } catch (e) {
    throw new Error(errorMessage(e, "Couldn’t merge these profiles."), { cause: e });
  }
  if (!result.ok) throw new Error("Couldn’t merge these profiles. Try again.");
  const token = result.undoToken;
  const undo = token
    ? async () => {
        const res = await call("org.undoMergePeople", { undoToken: token });
        if (!res.ok || res.restored === false) throw new Error("Couldn’t undo the merge. It may have already been undone.");
        announceIdentityChange({ primaryKey: res.primaryKey }, { label: "Merge undone" });
      }
    : undefined;
  announceIdentityChange({ primaryKey: result.primaryKey, consumedKeys: result.consumedKeys }, { label, undo });
  return result;
}

/** Splits `aliasKey` back out of `primaryKey`; Undo merges it back in. Throws on failure. */
export async function unmergeAliasWithUndo(primaryKey: string, aliasKey: string, name: string): Promise<void> {
  let res: { ok: boolean; changed?: boolean };
  try {
    res = await call("org.unmergePersonAlias", { primaryKey, aliasKey });
  } catch (e) {
    throw new Error(errorMessage(e, `Couldn’t unmerge ${aliasKey}.`), { cause: e });
  }
  if (!res.ok) throw new Error(`Couldn’t unmerge ${aliasKey}. Try again.`);
  if (res.changed === false) {
    announceIdentityChange({ primaryKey }, { label: `${aliasKey} was already separate` });
    return;
  }
  announceIdentityChange(
    { primaryKey },
    {
      label: `Unmerged ${aliasKey} from ${name}`,
      undo: async () => {
        const back = await call("org.mergePeople", { primaryKey, sourceKeys: [aliasKey] });
        if (!back.ok) throw new Error("Couldn’t merge it back. Try again.");
        announceIdentityChange({ primaryKey: back.primaryKey, consumedKeys: back.consumedKeys }, { label: `Merged ${aliasKey} back` });
      },
    },
  );
}

// ── formatting ──────────────────────────────────────────────────────────────

export function formatSpeech(seconds: number): string {
  const s = Math.max(0, Math.round(seconds));
  if (s < 60) return `${s}s`;
  if (s < 3600) {
    const rest = s % 60;
    return rest ? `${Math.floor(s / 60)}m ${rest}s` : `${Math.floor(s / 60)}m`;
  }
  const m = Math.round((s % 3600) / 60);
  return m ? `${Math.floor(s / 3600)}h ${m}m` : `${Math.floor(s / 3600)}h`;
}

export function plural(n: number, one: string, many = `${one}s`): string {
  return `${n} ${n === 1 ? one : many}`;
}

export function formatPercent(value: number): string {
  return `${Math.round(value * 100)}%`;
}
