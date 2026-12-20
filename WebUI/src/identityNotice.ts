// Scoped external store for person merge / unmerge / dismiss notices and
// cross-remount suggestion resolution state.

import { useSyncExternalStore } from "react";
import { call, type MergePeopleResult } from "./bridge";

function norm(value: string | null | undefined): string {
  return value ? value.trim().toLowerCase() : "";
}

/** Normalized lowercase lookup variants (`bare` and `name:bare` for names, lowercase email). */
export function personKeyVariants(raw: string | null | undefined): string[] {
  const k = norm(raw);
  if (!k) return [];
  if (k.includes("@") && !k.startsWith("name:")) return [k];
  const bare = k.startsWith("name:") ? k.slice("name:".length).trim() : k;
  return bare ? [bare, `name:${bare}`] : [];
}

/** Deduplicated normalized variants (`bare` and `name:bare` for names, lowercase email) in order. */
export function expandPersonKeys(keys: Iterable<string | null | undefined>): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const raw of keys) {
    for (const variant of personKeyVariants(raw)) {
      if (!seen.has(variant)) {
        seen.add(variant);
        out.push(variant);
      }
    }
  }
  return out;
}

/** True when any identity key (including `name:`/bare variants) appears in both sets. */
export function keysIntersect(a: Iterable<string | null | undefined>, b: Iterable<string | null | undefined>): boolean {
  const expandedB = new Set(expandPersonKeys(b));
  if (expandedB.size === 0) return false;
  for (const raw of a) {
    for (const variant of personKeyVariants(raw)) {
      if (expandedB.has(variant)) return true;
    }
  }
  return false;
}

export type IdentityNoticePhase = "shown" | "closing";
export type IdentityNoticeOrigin = "card" | "inline";
export type IdentityNoticeSurface = "person" | "settings";
export type IdentityNoticeKind = "merged" | "dismissed" | "unmerged" | "undone";

export interface IdentityNotice {
  id: number;
  label: string;
  personKeys: string[];
  surface?: IdentityNoticeSurface;
  origin: IdentityNoticeOrigin;
  suggestionId?: string | null;
  kind: IdentityNoticeKind;
  phase: IdentityNoticePhase;
  durationMs: number;
  countdownSeq: number;
  undoing: boolean;
  undo?: () => Promise<void>;
  error?: string | null;
}

export interface IdentityNoticeInput {
  label: string;
  undo?: () => Promise<void>;
  personKeys?: Iterable<string | null | undefined>;
  surface?: IdentityNoticeSurface;
  origin?: IdentityNoticeOrigin;
  suggestionId?: string | null;
  kind?: IdentityNoticeKind;
}

export interface IdentityChange {
  primaryKey?: string | null;
  consumedKeys?: string[];
  restored?: boolean;
  suggestionId?: string | null;
}

const UNDO_NOTICE_MS = 6_000;
const FINAL_NOTICE_MS = 2_800;
const CLOSE_ANIM_MS = 260;
const RESUME_GRACE_MS = 1_500;
const EMPTY_SUGGESTIONS: ReadonlySet<string> = new Set();

let notice: IdentityNotice | null = null;
let noticeSeq = 0;
let noticeTimer: ReturnType<typeof setTimeout> | null = null;
let closeTimer: ReturnType<typeof setTimeout> | null = null;
let timerPaused = false;
let timerDeadline = 0;
let timerRemainingMs = 0;
let resolvedMeta = new Map<string, IdentityNoticeSurface | undefined>();
let resolvedSuggestions: ReadonlySet<string> = EMPTY_SUGGESTIONS;
let resolvedSuggestionGen = 0;
const noticeListeners = new Set<() => void>();
const changeListeners = new Set<(change: IdentityChange) => void>();
const resolvedListeners = new Set<() => void>();

/** True when `target` belongs to the person identified by `personKeys` (never true for unscoped notices). */
export function identityNoticeMatchesPerson(target: IdentityNotice | null, personKeys: ReadonlySet<string>): boolean {
  if (!target || target.personKeys.length === 0) return false;
  return keysIntersect(target.personKeys, personKeys);
}

function emitNotice() {
  for (const fn of noticeListeners) fn();
}

function emitResolved() {
  for (const fn of resolvedListeners) fn();
}

function commitResolved(nextMap: Map<string, IdentityNoticeSurface | undefined>) {
  resolvedMeta = nextMap;
  resolvedSuggestions = nextMap.size > 0 ? new Set(nextMap.keys()) : EMPTY_SUGGESTIONS;
  resolvedSuggestionGen += 1;
  emitResolved();
}

function clearTimers() {
  if (noticeTimer !== null) clearTimeout(noticeTimer);
  if (closeTimer !== null) clearTimeout(closeTimer);
  noticeTimer = null;
  closeTimer = null;
}

function resetTimerState() {
  clearTimers();
  timerPaused = false;
  timerDeadline = 0;
  timerRemainingMs = 0;
}

function defaultDurationMs(target: Pick<IdentityNotice, "undo" | "error">): number {
  return target.undo || target.error ? UNDO_NOTICE_MS : FINAL_NOTICE_MS;
}

function armTimer(ms?: number) {
  clearTimers();
  if (!notice || notice.phase === "closing" || notice.undoing) return;
  const duration = Math.max(0, ms ?? defaultDurationMs(notice));
  timerRemainingMs = duration;
  if (timerPaused) {
    timerDeadline = 0;
    return;
  }
  const id = notice.id;
  timerDeadline = Date.now() + duration;
  noticeTimer = setTimeout(() => {
    noticeTimer = null;
    if (notice?.id === id) dismissIdentityNotice(id);
  }, duration);
}

/** Remaining auto-close time in ms for `noticeId`, synced with pause/undo state. */
export function getIdentityNoticeRemainingMs(noticeId: number): number {
  if (!notice || notice.id !== noticeId || notice.phase === "closing") return 0;
  if (timerPaused || notice.undoing || noticeTimer === null) return Math.max(0, timerRemainingMs);
  return Math.max(0, timerDeadline - Date.now());
}

/** Pauses auto-dismiss while the user hovers or focuses the active notice. */
export function pauseIdentityNoticeTimer() {
  if (timerPaused) return;
  timerPaused = true;
  if (!notice || notice.phase === "closing" || notice.undoing || noticeTimer === null) return;
  clearTimeout(noticeTimer);
  noticeTimer = null;
  timerRemainingMs = Math.max(0, timerDeadline - Date.now());
  timerDeadline = 0;
}

/** Resumes auto-dismiss with at least 1.5s grace so leaving near timeout never snaps shut. */
export function resumeIdentityNoticeTimer() {
  if (!timerPaused) return;
  timerPaused = false;
  if (!notice || notice.phase === "closing" || notice.undoing) return;
  if (timerRemainingMs < RESUME_GRACE_MS) {
    notice = { ...notice, durationMs: RESUME_GRACE_MS, countdownSeq: notice.countdownSeq + 1 };
    armTimer(RESUME_GRACE_MS);
    emitNotice();
    return;
  }
  armTimer(timerRemainingMs);
}

/** Transitions the current notice into its closing animation, then clears it. */
export function dismissIdentityNotice(expectedId?: number) {
  if (!notice || notice.phase === "closing" || notice.undoing) return;
  if (expectedId !== undefined && notice.id !== expectedId) return;
  resetTimerState();
  const closingId = notice.id;
  notice = { ...notice, phase: "closing" };
  emitNotice();
  closeTimer = setTimeout(() => {
    closeTimer = null;
    if (notice?.id === closingId) clearIdentityNotice();
  }, CLOSE_ANIM_MS);
}

/** Immediately clears the active notice, optionally scoped to one surface. */
export function clearIdentityNotice(opts?: { surface?: IdentityNoticeSurface }) {
  if (opts?.surface && notice?.surface !== opts.surface) return;
  resetTimerState();
  if (notice === null) return;
  notice = null;
  emitNotice();
}

/** Clears all locally suppressed suggestion IDs (for test isolation). */
export function clearResolvedSuggestions() {
  if (resolvedMeta.size > 0) commitResolved(new Map());
}

function updateResolvedForChange(change: IdentityChange, next: IdentityNoticeInput | null) {
  let changed = false;
  const nextResolved = new Map(resolvedMeta);
  if (change.restored && change.suggestionId) {
    changed = nextResolved.delete(change.suggestionId);
  }
  if (next?.origin === "card" && next.suggestionId && !nextResolved.has(next.suggestionId)) {
    nextResolved.set(next.suggestionId, next.surface);
    changed = true;
  }
  if (changed) commitResolved(nextResolved);
}

function buildIdentityNotice(change: IdentityChange, next: IdentityNoticeInput): IdentityNotice {
  const fallbackKeys = change.primaryKey ? [change.primaryKey] : [];
  const personKeys = expandPersonKeys(next.personKeys !== undefined ? next.personKeys : fallbackKeys);
  const durationMs = defaultDurationMs(next);
  return {
    id: ++noticeSeq,
    label: next.label,
    personKeys,
    surface: next.surface,
    origin: next.origin ?? "inline",
    suggestionId: next.suggestionId ?? null,
    kind: next.kind ?? "merged",
    phase: "shown",
    durationMs,
    countdownSeq: 0,
    undoing: false,
    undo: next.undo,
    error: null,
  };
}

/** Shows `next` in matching mounted banners/slots and tells listeners people changed. */
export function announceIdentityChange(change: IdentityChange, next: IdentityNoticeInput | null) {
  resetTimerState();
  updateResolvedForChange(change, next);
  if (next) {
    notice = buildIdentityNotice(change, next);
    armTimer(notice.durationMs);
  } else {
    notice = null;
  }
  emitNotice();
  for (const fn of changeListeners) fn(change);
}

/** Generation counter for resolved suggestion changes, guarding async snapshot reconciliation. */
export function currentSuggestionResolutionGen(): number {
  return resolvedSuggestionGen;
}

function isOtherSurface(surface: IdentityNoticeSurface | undefined, entrySurface: IdentityNoticeSurface | undefined): boolean {
  return surface !== undefined && entrySurface !== undefined && entrySurface !== surface;
}

/** Prunes locally resolved suggestion IDs once backend data has dropped them. */
export function reconcileResolvedSuggestions(
  presentIds: Iterable<string>,
  expectedGen?: number,
  surface?: IdentityNoticeSurface,
): void {
  if (expectedGen !== undefined && expectedGen !== resolvedSuggestionGen) return;
  if (resolvedMeta.size === 0) return;
  const present = new Set(presentIds);
  let changed = false;
  const nextMap = new Map<string, IdentityNoticeSurface | undefined>();
  for (const [id, entrySurface] of resolvedMeta) {
    if (present.has(id) || isOtherSurface(surface, entrySurface)) nextMap.set(id, entrySurface);
    else changed = true;
  }
  if (changed) commitResolved(nextMap);
}

function setNoticeError(id: number, error: string) {
  if (!notice || notice.id !== id) return;
  notice = {
    ...notice,
    undoing: false,
    phase: "shown",
    error,
    durationMs: UNDO_NOTICE_MS,
    countdownSeq: notice.countdownSeq + 1,
  };
  armTimer(UNDO_NOTICE_MS);
  emitNotice();
}

function canRunUndo(target: IdentityNotice): target is IdentityNotice & { undo: () => Promise<void> } {
  return Boolean(target.undo && notice && notice.id === target.id && !notice.undoing && notice.phase !== "closing");
}

function finishInFlightUndo(targetId: number) {
  if (!notice || notice.id !== targetId || !notice.undoing) return;
  const nextMs = Math.max(RESUME_GRACE_MS, timerRemainingMs || notice.durationMs);
  notice = { ...notice, undoing: false, durationMs: nextMs, countdownSeq: notice.countdownSeq + 1 };
  armTimer(nextMs);
  emitNotice();
}

/** Runs the notice's Undo once; keeps timer paused and state locked across remounts until settled. */
export async function runIdentityUndo(target: IdentityNotice): Promise<void> {
  if (!canRunUndo(target)) return;
  if (!timerPaused && noticeTimer !== null) {
    timerRemainingMs = Math.max(0, timerDeadline - Date.now());
  }
  clearTimers();
  timerDeadline = 0;
  notice = { ...target, error: null, undoing: true };
  emitNotice();
  try {
    await target.undo();
    finishInFlightUndo(target.id);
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

function subscribeResolved(fn: () => void) {
  resolvedListeners.add(fn);
  return () => {
    resolvedListeners.delete(fn);
  };
}

export function useIdentityNotice(): IdentityNotice | null {
  return useSyncExternalStore(subscribeNotice, () => notice, () => null);
}

export function useResolvedSuggestionIds(): ReadonlySet<string> {
  return useSyncExternalStore(subscribeResolved, () => resolvedSuggestions, () => EMPTY_SUGGESTIONS);
}

// ── actions ─────────────────────────────────────────────────────────────────

function errorMessage(e: unknown, fallback: string): string {
  if (e instanceof Error && e.message) return e.message;
  return typeof e === "string" && e ? e : fallback;
}

type MergeNoticeOptions = {
  surface?: IdentityNoticeSurface;
  origin?: IdentityNoticeOrigin;
  suggestionId?: string | null;
  personKey?: string;
};

function resolveMergeNoticeKey(
  resolvedPrimary: string,
  consumedKeys: string[] | undefined,
  initiatorKey: string | undefined,
): string {
  if (!initiatorKey) return resolvedPrimary;
  const touched = [resolvedPrimary, ...(consumedKeys ?? [])];
  return keysIntersect([initiatorKey], touched) ? resolvedPrimary : initiatorKey;
}

function buildMergeUndo(token: string | null | undefined, noticePersonKey: string, opts?: MergeNoticeOptions) {
  if (!token) return undefined;
  return async () => {
    const res = await call("org.undoMergePeople", { undoToken: token });
    if (!res.ok || res.restored === false) throw new Error("Couldn’t undo the merge. It may have already been undone.");
    announceIdentityChange(
      { primaryKey: res.primaryKey, restored: true, suggestionId: opts?.suggestionId ?? null },
      { label: "Merge undone", personKeys: [noticePersonKey], surface: opts?.surface, origin: "inline", kind: "undone" },
    );
  };
}

/** Merges `sourceKeys` into `primaryKey` and posts a scoped Undo notice. Throws on failure. */
export async function mergePeopleWithUndo(
  params: { primaryKey: string; sourceKeys: string[]; rejectedKeys?: string[]; displayName?: string },
  label: string,
  opts?: MergeNoticeOptions,
): Promise<MergePeopleResult> {
  let result: MergePeopleResult;
  try {
    result = await call("org.mergePeople", params);
  } catch (e) {
    throw new Error(errorMessage(e, "Couldn’t merge these profiles."), { cause: e });
  }
  if (!result.ok) throw new Error("Couldn’t merge these profiles. Try again.");
  const resolvedPrimary = result.primaryKey || params.primaryKey;
  const noticePersonKey = resolveMergeNoticeKey(resolvedPrimary, result.consumedKeys, opts?.personKey);
  const undo = buildMergeUndo(result.undoToken, noticePersonKey, opts);
  announceIdentityChange(
    { primaryKey: resolvedPrimary, consumedKeys: result.consumedKeys },
    {
      label,
      undo,
      personKeys: [noticePersonKey],
      surface: opts?.surface,
      origin: opts?.origin ?? "inline",
      suggestionId: opts?.suggestionId ?? null,
      kind: "merged",
    },
  );
  return result;
}

/** Splits `aliasKey` back out of `primaryKey`; Undo merges it back in. Throws on failure. */
export async function unmergeAliasWithUndo(
  primaryKey: string,
  aliasKey: string,
  name: string,
  opts?: { surface?: IdentityNoticeSurface },
): Promise<void> {
  let res: { ok: boolean; changed?: boolean };
  try {
    res = await call("org.unmergePersonAlias", { primaryKey, aliasKey });
  } catch (e) {
    throw new Error(errorMessage(e, `Couldn’t unmerge ${aliasKey}.`), { cause: e });
  }
  if (!res.ok) throw new Error(`Couldn’t unmerge ${aliasKey}. Try again.`);
  if (res.changed === false) {
    announceIdentityChange(
      { primaryKey },
      { label: `${aliasKey} was already separate`, personKeys: [primaryKey], surface: opts?.surface, origin: "inline", kind: "unmerged" },
    );
    return;
  }
  announceIdentityChange(
    { primaryKey },
    {
      label: `Unmerged ${aliasKey} from ${name}`,
      personKeys: [primaryKey],
      surface: opts?.surface,
      origin: "inline",
      kind: "unmerged",
      undo: async () => {
        const back = await call("org.mergePeople", { primaryKey, sourceKeys: [aliasKey] });
        if (!back.ok) throw new Error("Couldn’t merge it back. Try again.");
        const backPrimary = back.primaryKey || primaryKey;
        announceIdentityChange(
          { primaryKey: backPrimary, consumedKeys: back.consumedKeys },
          { label: `Merged ${aliasKey} back`, personKeys: [backPrimary], surface: opts?.surface, origin: "inline", kind: "merged" },
        );
      },
    },
  );
}
