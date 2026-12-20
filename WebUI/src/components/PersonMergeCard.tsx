import { useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { call, type VoiceMergeMemberDTO, type VoiceMergePairEvidenceDTO, type VoiceMergeSuggestionDTO } from "../bridge";
import {
  announceIdentityChange,
  expandPersonKeys,
  formatPercent,
  formatSpeech,
  identityNoticeMatchesPerson,
  mergePeopleWithUndo,
  plural,
  useIdentityNotice,
  useResolvedSuggestionIds,
  type IdentityNotice,
  type IdentityNoticeSurface,
} from "../personIdentity";
import { Icons } from "./Icons";
import { PersonFace } from "./PersonFace";
import { IdentityNoticeRow } from "./PersonIdentity";
import "./person-merge.css";

const listFormat = new Intl.ListFormat("en", { style: "long", type: "conjunction" });

function tierLabel(tier: string): string {
  if (tier === "high") return "High confidence";
  if (tier === "likely") return "Likely match";
  return "Possible match";
}

/** "Are Alex Chen and Alex C. the same person?" — names deduped so three
 *  "Alex Chen" profiles read as one question instead of a stutter. */
export function mergeQuestion(members: VoiceMergeMemberDTO[]): string {
  const names: string[] = [];
  for (const m of members) {
    const n = m.displayName.trim() || m.email || m.key;
    if (!names.some((x) => x.toLowerCase() === n.toLowerCase())) names.push(n);
  }
  if (names.length <= 1) return `Are these ${members.length} ${names[0]} profiles the same person?`;
  return `Are ${listFormat.format(names)} the same person?`;
}

function sameKey(a: string, b: string): boolean {
  return a.trim().toLowerCase() === b.trim().toLowerCase();
}

function pairFor(pairwise: VoiceMergePairEvidenceDTO[], a: string, b: string): VoiceMergePairEvidenceDTO | undefined {
  return pairwise.find((p) => (sameKey(p.leftKey, a) && sameKey(p.rightKey, b)) || (sameKey(p.leftKey, b) && sameKey(p.rightKey, a)));
}

/** Voice similarity of `member` to the chosen primary: measured pair first,
 *  the backend's figure when the primary is still the recommended one. */
function similarityTo(suggestion: VoiceMergeSuggestionDTO, member: VoiceMergeMemberDTO, primaryKey: string): number | null {
  if (sameKey(member.key, primaryKey)) return null;
  const pair = pairFor(suggestion.pairwise, member.key, primaryKey);
  if (pair) return pair.similarity;
  if (sameKey(primaryKey, suggestion.recommendedPrimaryKey) && member.similarityToPrimary != null) return member.similarityToPrimary;
  return null;
}

function memberMeta(m: VoiceMergeMemberDTO): string[] {
  const parts: string[] = [];
  if (m.hasVoiceprint && m.speechSeconds > 0) parts.push(`${formatSpeech(m.speechSeconds)} speech`);
  parts.push(plural(m.meetingCount, "meeting"));
  return parts;
}

function memberLabel(m: VoiceMergeMemberDTO): string {
  const id = m.email || m.key;
  return id.toLowerCase() === m.displayName.trim().toLowerCase() ? m.displayName : `${m.displayName} (${id})`;
}

function MemberRow({
  member,
  checked,
  isPrimary,
  similarity,
  disabled,
  radioName,
  onToggle,
  onMakePrimary,
}: {
  member: VoiceMergeMemberDTO;
  checked: boolean;
  isPrimary: boolean;
  similarity: number | null;
  disabled: boolean;
  radioName: string;
  onToggle: () => void;
  onMakePrimary: () => void;
}) {
  const emails = [member.email, ...(member.aliasEmails ?? [])].filter((e): e is string => Boolean(e));
  const who = memberLabel(member);
  return (
    <li className={"pmc-m" + (checked ? "" : " off")}>
      <label className="pmc-check">
        <input type="checkbox" checked={checked} disabled={disabled} onChange={onToggle} aria-label={`Include ${who}`} />
        <span className="pmc-box" aria-hidden="true">{checked && <Icons.check />}</span>
      </label>
      <PersonFace className="face pmc-face" name={member.displayName} email={member.email} aliasEmails={member.aliasEmails} seed={member.key} letters={2} />
      <div className="pmc-m-w">
        <span className="pmc-name">{member.displayName}</span>
        <div className="pmc-m-d">
          {emails.length > 0 && <span className="pmc-m-e">{emails.map((e) => <span key={e}>{e}</span>)}</span>}
          <span className="pmc-m-meta">
            {similarity != null && <span data-tip="Voice similarity to the primary profile">{formatPercent(similarity)} voice</span>}
            {memberMeta(member).map((part) => <span key={part}>{part}</span>)}
          </span>
        </div>
      </div>
      <label className={"pmc-prim" + (isPrimary ? " on" : "")} data-tip={isPrimary ? "Name and email the merged profile keeps" : "Keep this name and email"}>
        <input type="radio" name={radioName} checked={isPrimary} disabled={disabled || !checked} onChange={onMakePrimary} aria-label={`Keep ${who} as primary`} />
        <span>{isPrimary ? "Primary" : "Make primary"}</span>
      </label>
    </li>
  );
}

function PairStats({ p }: { p: VoiceMergePairEvidenceDTO }) {
  if (p.similarity == null && p.lowerQuartileSimilarity == null && p.zScore == null && p.margin == null) {
    return null;
  }
  return (
    <div className="pmc-pair-stats">
      {p.similarity != null && <span data-tip="Median voice similarity">{formatPercent(p.similarity)} voice</span>}
      {p.lowerQuartileSimilarity != null && <span data-tip="Lower-quartile similarity across samples">{formatPercent(p.lowerQuartileSimilarity)} low</span>}
      {p.zScore != null && <span data-tip="Standard deviations above typical different-speaker similarity">z {p.zScore.toFixed(1)}</span>}
      {p.margin != null && <span data-tip="Lead over the next-closest speaker">margin {p.margin.toFixed(1)}</span>}
    </div>
  );
}

function PairwiseEvidence({ suggestion, nameFor }: { suggestion: VoiceMergeSuggestionDTO; nameFor: (key: string) => string }) {
  return (
    <ul className="pmc-pairs">
      {suggestion.pairwise.map((p) => (
        <li key={`${p.leftKey}|${p.rightKey}`}>
          <div className="pmc-pair-h">
            <span className="pmc-pair-n">{nameFor(p.leftKey)} <span aria-hidden="true">↔</span><span className="sr-only">and</span> {nameFor(p.rightKey)}</span>
            <span className="pmc-pair-rule">{p.rule}</span>
          </div>
          <PairStats p={p} />
          {p.reasons.length > 0 && <p className="pmc-pair-why">{p.reasons.join(" · ")}</p>}
        </li>
      ))}
    </ul>
  );
}

function WhyTheseMatch({ suggestion, nameFor }: { suggestion: VoiceMergeSuggestionDTO; nameFor: (key: string) => string }) {
  const uid = useId();
  const [open, setOpen] = useState(false);
  const reasons = suggestion.reasons.slice(0, 4);
  if (suggestion.pairwise.length === 0 && reasons.length === 0) return null;
  const avg = suggestion.acousticSimilarity;
  return (
    <div className="pmc-why">
      <button type="button" className="pmc-why-t" aria-expanded={open} aria-controls={uid} onClick={() => setOpen((v) => !v)}>
        <span>Why these match</span>
        <Icons.chevDown />
        {avg != null && <span className="pmc-why-n">{formatPercent(avg)} avg voice</span>}
      </button>
      {open && (
        <div id={uid} className="pmc-why-b">
          <ul className="pmc-reasons">{reasons.map((r) => <li key={r}>{r}</li>)}</ul>
          <PairwiseEvidence suggestion={suggestion} nameFor={nameFor} />
        </div>
      )}
    </div>
  );
}

function CardHeader({ suggestion, headingId }: { suggestion: VoiceMergeSuggestionDTO; headingId: string }) {
  return (
    <header className="pmc-h">
      <h3 className="pmc-q" id={headingId}>{mergeQuestion(suggestion.members)}</h3>
      <span className="pmc-tier" data-tip={`${formatPercent(suggestion.confidence)} match confidence`}>{tierLabel(suggestion.confidenceTier)}</span>
    </header>
  );
}

function footerNote(count: number, primary: VoiceMergeMemberDTO | undefined): string {
  if (count < 2) return "Select at least two profiles to merge.";
  if (!primary) return "";
  return primary.email ? `Keeps ${primary.displayName} · ${primary.email}` : `Keeps ${primary.displayName}`;
}

function CardFooter({
  count,
  primary,
  busy,
  onDismiss,
  onMerge,
}: {
  count: number;
  primary: VoiceMergeMemberDTO | undefined;
  busy: "merge" | "dismiss" | null;
  onDismiss: () => void;
  onMerge: () => void;
}) {
  return (
    <footer className="pmc-f">
      <span className={"pmc-f-note" + (count < 2 ? " warn" : "")}>{footerNote(count, primary)}</span>
      <button type="button" className="btn g sm" disabled={busy !== null} onClick={onDismiss}>{busy === "dismiss" ? "Saving…" : "Not the same"}</button>
      <button type="button" className="btn p sm" disabled={busy !== null || count < 2} onClick={onMerge}>{busy === "merge" ? "Merging…" : `Merge ${plural(count, "profile")}`}</button>
    </footer>
  );
}

/** Which members are in, and whose name/email the merged profile keeps.
 *  Unchecking the primary hands it to the first member still checked. */
function useMergeSelection(suggestion: VoiceMergeSuggestionDTO) {
  const memberKeys = suggestion.members.map((m) => m.key);
  const sig = `${suggestion.id}|${memberKeys.join(",")}`;
  const [state, setState] = useState(() => ({
    sig,
    checked: new Set(memberKeys),
    primary: suggestion.recommendedPrimaryKey,
  }));
  const active = state.sig === sig
    ? state
    : { sig, checked: new Set(memberKeys), primary: suggestion.recommendedPrimaryKey };

  const included = suggestion.members.filter((m) => active.checked.has(m.key));
  const primaryKey = included.some((m) => m.key === active.primary) ? active.primary : included[0]?.key;
  const toggle = (key: string) => {
    const next = new Set(active.checked);
    if (next.has(key)) next.delete(key);
    else next.add(key);
    const fallback = suggestion.members.find((m) => next.has(m.key));
    const nextPrimary = key === active.primary && !next.has(key) && fallback ? fallback.key : active.primary;
    setState({ sig, checked: next, primary: nextPrimary });
  };
  const setPrimary = (key: string) => {
    setState({ sig, checked: active.checked, primary: key });
  };
  return {
    checked: active.checked,
    included,
    primaryKey,
    primaryMember: suggestion.members.find((m) => m.key === primaryKey),
    excluded: suggestion.members.filter((m) => !active.checked.has(m.key)),
    toggle,
    setPrimary,
  };
}

function errorText(e: unknown): string {
  return e instanceof Error ? e.message : String(e);
}

type Outcome = "merged" | "dismissed";

/** The question itself: who, which profile to keep, and the two answers. */
function MergeForm({
  suggestion,
  personKey,
  surface,
  headingId,
  onStart,
  onResolved,
}: {
  suggestion: VoiceMergeSuggestionDTO;
  personKey?: string;
  surface?: IdentityNoticeSurface;
  headingId: string;
  onStart: () => void;
  onResolved: (outcome: Outcome) => void;
}) {
  const uid = useId();
  const sel = useMergeSelection(suggestion);
  const [{ busy, error }, setStatus] = useState<{ busy: "merge" | "dismiss" | null; error: string | null }>({ busy: null, error: null });
  const clearError = () => setStatus((s) => ({ ...s, error: null }));
  const names = useMemo(
    () => new Map(suggestion.members.map((m) => [m.key.toLowerCase(), m.email ? `${m.displayName} (${m.email})` : m.displayName])),
    [suggestion.members],
  );

  const run = async (kind: "merge" | "dismiss", action: () => Promise<void>) => {
    if (busy) return;
    onStart();
    setStatus({ busy: kind, error: null });
    try {
      await action();
      setStatus({ busy: null, error: null });
      onResolved(kind === "merge" ? "merged" : "dismissed");
    } catch (e) {
      setStatus({ busy: null, error: errorText(e) });
    }
  };

  const merge = () => run("merge", async () => {
    const primaryKey = sel.primaryKey;
    if (!primaryKey || sel.included.length < 2) throw new Error("Select at least two profiles to merge.");
    const rejectedKeys = sel.excluded.map((m) => m.key);
    const chosenDisplayName = sel.primaryMember?.displayName.trim();
    await mergePeopleWithUndo(
      {
        primaryKey,
        sourceKeys: sel.included.filter((m) => m.key !== primaryKey).map((m) => m.key),
        ...(chosenDisplayName ? { displayName: chosenDisplayName } : {}),
        ...(rejectedKeys.length ? { rejectedKeys } : {}),
      },
      `Merged ${plural(sel.included.length, "profile")} into ${sel.primaryMember ? sel.primaryMember.displayName : primaryKey}`,
      { surface, origin: "card", suggestionId: suggestion.id, personKey },
    );
  });

  const dismiss = () => run("dismiss", async () => {
    const res = await call("org.dismissPersonMerge", { keys: suggestion.members.map((m) => m.key) });
    if (!res.ok) throw new Error("Couldn’t dismiss this suggestion. Try again.");
    announceIdentityChange({}, {
      label: "Kept as separate people",
      ...(personKey ? { personKeys: [personKey] } : {}),
      surface,
      origin: "card",
      suggestionId: suggestion.id,
      kind: "dismissed",
    });
  });

  return (
    <>
      <CardHeader suggestion={suggestion} headingId={headingId} />
      <ul className="pmc-list" aria-label="Profiles to merge">
        {suggestion.members.map((m) => (
          <MemberRow
            key={m.key}
            member={m}
            checked={sel.checked.has(m.key)}
            isPrimary={m.key === sel.primaryKey}
            similarity={sel.primaryKey ? similarityTo(suggestion, m, sel.primaryKey) : null}
            disabled={busy !== null}
            radioName={`${uid}-primary`}
            onToggle={() => { clearError(); sel.toggle(m.key); }}
            onMakePrimary={() => sel.setPrimary(m.key)}
          />
        ))}
      </ul>
      <WhyTheseMatch suggestion={suggestion} nameFor={(key) => names.get(key.toLowerCase()) ?? key} />
      {error && (
        <p className="pmc-err" role="alert">
          <span>{error}</span>
          <button type="button" className="md-link" onClick={clearError}>Dismiss</button>
        </p>
      )}
      <CardFooter count={sel.included.length} primary={sel.primaryMember} busy={busy} onDismiss={() => void dismiss()} onMerge={() => void merge()} />
    </>
  );
}

const MORPH = { duration: 260, easing: "cubic-bezier(.2, 0, 0, 1)" };

/** Eases `el` from `from` px to the height its new content needs. */
function morphHeight(el: HTMLElement | null, from: number) {
  const reduced = typeof window.matchMedia === "function" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  if (!el || from === 0 || !("animate" in el) || reduced) return;
  el.animate([{ height: `${from}px` }, { height: `${el.offsetHeight}px` }], MORPH);
}

/** One card surface for a suggestion and the notice that answers it. The same
 *  element carries both, so the question shrinks into its result in place and
 *  stays put when the reload drops the suggestion a moment later. */
function MergeShell({
  suggestion,
  notice,
  compact,
  personKey,
  surface,
  onResolved,
}: {
  suggestion: VoiceMergeSuggestionDTO | null;
  notice: IdentityNotice | null;
  compact?: boolean;
  personKey?: string;
  surface?: IdentityNoticeSurface;
  onResolved?: (outcome: Outcome) => void;
}) {
  const headingId = useId();
  const resolved = useResolvedSuggestionIds();
  const shell = useRef<HTMLElement>(null);
  const formHeight = useRef(0);
  const morphed = notice !== null;

  useLayoutEffect(() => {
    if (morphed) morphHeight(shell.current, formHeight.current);
    formHeight.current = 0;
  }, [morphed]);

  const className = "pmc" + (compact ? " compact" : "");
  // Both returns are the same <section> to React, so the element carries over.
  if (notice) {
    return (
      <section ref={shell} className={`${className} morphed`} data-phase={notice.phase}>
        <IdentityNoticeRow notice={notice} />
      </section>
    );
  }
  if (!suggestion || resolved.has(suggestion.id)) return null;
  return (
    <section ref={shell} className={className} aria-labelledby={headingId}>
      <MergeForm
        suggestion={suggestion}
        personKey={personKey}
        surface={surface}
        headingId={headingId}
        onStart={() => { formHeight.current = shell.current ? shell.current.offsetHeight : 0; }}
        onResolved={(outcome) => {
          onResolved?.(outcome);
        }}
      />
    </section>
  );
}

function cardNoticeMatchesScope(
  notice: IdentityNotice,
  personKeys: ReadonlySet<string> | undefined,
  surface: IdentityNoticeSurface | undefined,
): boolean {
  if (surface === "settings") return notice.surface === "settings";
  if (notice.surface === "settings") return false;
  return !personKeys || identityNoticeMatchesPerson(notice, personKeys);
}

/** Shared matching rule for card-origin notices across PersonScreen, Settings, and standalone cards. */
export function cardNoticeMatches(
  notice: IdentityNotice | null,
  opts: {
    suggestionId?: string;
    personKeys?: ReadonlySet<string>;
    surface?: IdentityNoticeSurface;
  },
): notice is IdentityNotice {
  if (!notice || notice.origin !== "card") return false;
  if (!cardNoticeMatchesScope(notice, opts.personKeys, opts.surface)) return false;
  if (opts.suggestionId === undefined) return true;
  return notice.suggestionId === opts.suggestionId || (opts.surface === "settings" && !notice.suggestionId);
}

/** Multi-way "same person?" card. Settings shows the full card, the Person
 *  screen the `compact` one. Merging or dismissing turns the card into its own
 *  completion notice. */
export function PersonMergeCard({
  suggestion,
  compact = false,
  personKey,
  personKeys,
  surface,
  onResolved,
}: {
  suggestion: VoiceMergeSuggestionDTO;
  compact?: boolean;
  personKey?: string;
  personKeys?: ReadonlySet<string>;
  surface?: IdentityNoticeSurface;
  onResolved?: (outcome: Outcome) => void;
}) {
  const notice = useIdentityNotice();
  const scopedKeys = useMemo(
    () => personKeys ?? (personKey ? new Set(expandPersonKeys([personKey])) : undefined),
    [personKeys, personKey],
  );
  const matched = cardNoticeMatches(notice, { suggestionId: suggestion.id, personKeys: scopedKeys, surface }) ? notice : null;
  return (
    <MergeShell
      suggestion={suggestion}
      notice={matched}
      compact={compact}
      personKey={personKey}
      surface={surface}
      onResolved={onResolved}
    />
  );
}

/** Suggestions still actionable plus the card currently morphing into `notice`. */
export function visibleMergeSuggestions(
  suggestions: readonly VoiceMergeSuggestionDTO[],
  resolved: ReadonlySet<string>,
  notice: IdentityNotice | null,
): VoiceMergeSuggestionDTO[] {
  const answeredId = notice?.suggestionId ?? null;
  return suggestions.filter((s) => !resolved.has(s.id) || s.id === answeredId);
}

/** Suggestion cards plus the card `notice` that answers one of them. Once the
 *  answered suggestion is gone from `suggestions`, its card keeps its key and
 *  its place in the list until the notice has closed. */
export function MergeCardList({
  suggestions,
  notice,
  compact,
  personKey,
  surface,
}: {
  suggestions: VoiceMergeSuggestionDTO[];
  notice: IdentityNotice | null;
  compact?: boolean;
  personKey?: string;
  surface?: IdentityNoticeSurface;
}) {
  const resolved = useResolvedSuggestionIds();
  const answeredId = notice ? notice.suggestionId || `notice-${notice.id}` : null;
  const visible = visibleMergeSuggestions(suggestions, resolved, notice);
  const orphaned = answeredId !== null && !visible.some((s) => s.id === answeredId);
  const ids = visible.map((s) => s.id).join("\n");
  const [lastIds, setLastIds] = useState(ids);
  if (!orphaned && ids !== lastIds) setLastIds(ids);

  const cards: { id: string; suggestion: VoiceMergeSuggestionDTO | null }[] = visible.map((s) => ({ id: s.id, suggestion: s }));
  if (orphaned) cards.splice(Math.max(0, lastIds.split("\n").indexOf(answeredId)), 0, { id: answeredId, suggestion: null });
  return cards.map((c) => (
    <MergeShell
      key={c.id}
      suggestion={c.suggestion}
      notice={c.id === answeredId ? notice : null}
      compact={compact}
      personKey={personKey}
      surface={surface}
    />
  ));
}

/** The Person screen's merge slot: the current suggestion, and the completion
 *  of the last one when it belongs to this person. */
export function PersonMergeSlot({
  suggestion,
  personKey,
  personKeys,
  compact,
  surface,
}: {
  suggestion?: VoiceMergeSuggestionDTO | null;
  personKey: string;
  personKeys: ReadonlySet<string>;
  compact?: boolean;
  surface?: IdentityNoticeSurface;
}) {
  const notice = useIdentityNotice();
  const matched = cardNoticeMatches(notice, { personKeys, surface }) ? notice : null;
  return (
    <MergeCardList
      suggestions={suggestion ? [suggestion] : []}
      notice={matched}
      compact={compact}
      personKey={personKey}
      surface={surface}
    />
  );
}
