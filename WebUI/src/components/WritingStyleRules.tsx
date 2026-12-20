import { useEffect, useId, useRef, useState, type ReactNode, type SubmitEvent } from "react";
import { Switch } from "@base-ui/react/switch";
import type { WritingStyleRule } from "../bridge";
import { byPlatform } from "../platform";
import { subscribeFullSettings } from "../settingsCache";
import {
  APP_PRESETS,
  addAppRule,
  appRule,
  cleanMatch,
  findByMatch,
  MAX_APP_RULES,
  MAX_LABEL,
  MAX_MATCH,
  MAX_NOTE,
  notePaused,
  patchRule,
  removeRule,
  rulePreview,
  ruleSummary,
  SURFACES,
  surfaceRule,
  type DefaultPolish,
} from "../writingStyleRules";
import { Icons } from "./Icons";
import { PresetSegmented } from "./SettingsLayout";

// Settings › Dictation › Advanced › Writing style rules: how dictated text looks
// on each surface, and in single apps or sites. Every control saves by itself.

const OPENING = [
  { id: "default", label: "Default" },
  { id: "lowercase", label: "lowercase" },
  { id: "sentence_case", label: "Sentence case" },
] as const;
const PERIOD = [
  { id: "default", label: "Default" },
  { id: "omit", label: "Omit period" },
  { id: "always", label: "Always period" },
] as const;
const BULLETS = [
  { id: "default", label: "Default" },
  { id: "off", label: "Never bullets" },
] as const;
const POLISH = [
  { id: "surface", label: "Surface default" },
  { id: "verbatim", label: "Verbatim" },
  { id: "clean", label: "Clean" },
  { id: "polished", label: "Polished" },
] as const;

type Rules = WritingStyleRule[];
type SaveRules = (rules: Rules) => Promise<void> | void;
type Edit = (rules: Rules) => Rules;
type EditRules = (edit: Edit) => Promise<void> | void;

interface RuleContext {
  aiCleanupEnabled?: boolean;
  autoPunctuationEnabled?: boolean;
  defaultPolish?: DefaultPolish;
  rulesPausedReason?: string | null;
  disabled?: boolean;
}

/** Edits show at once and save one at a time. When `onEdit` is supplied by the parent
 *  settings queue, edits compose on that shared queue so global presets can't race.
 *  Standalone callers using `onChange` fall back to the local queue. */
function useQueuedRules(rules: Rules, onChange?: SaveRules, onEdit?: EditRules): [Rules, (edit: Edit) => void] {
  const [draft, setDraft] = useState<Rules | null>(null);
  const props = useRef({ rules, onChange, onEdit });
  const queue = useRef<{ latest: Rules | null; saving: boolean }>({ latest: null, saving: false });

  useEffect(() => {
    props.current = { rules, onChange, onEdit };
  });

  const save = async () => {
    const q = queue.current;
    if (q.saving) return;
    q.saving = true;
    let sent: Rules | null = null;
    try {
      while (q.latest && q.latest !== sent) {
        sent = q.latest;
        await props.current.onChange?.(sent);
      }
    } finally {
      q.saving = false;
      q.latest = null;
      setDraft(null);
    }
  };

  const edit = (change: Edit) => {
    if (props.current.onEdit) {
      void props.current.onEdit(change);
      return;
    }
    const current = queue.current.latest ?? props.current.rules;
    const next = change(current);
    if (next === current) return;
    queue.current.latest = next;
    setDraft(next);
    void save();
  };

  return [draft ?? rules, edit];
}

type TargetDraft = { text: string; targetKey: string } | null;

const matchingDraft = (state: TargetDraft, targetKey: string): string | null =>
  state && state.targetKey === targetKey ? state.text : null;

const appTargetKey = (rule: WritingStyleRule): string =>
  rule.scope === "app" ? (rule.appMatch ?? "").trim().toLowerCase() : rule.scope;

function useClearDraftOnTargetChange(
  isAppRule: boolean,
  ruleId: string,
  onTargetUpdate: (nextTarget: string | null) => void,
) {
  const latest = useRef(onTargetUpdate);
  useEffect(() => {
    latest.current = onTargetUpdate;
  });
  useEffect(() => {
    if (!isAppRule) return;
    return subscribeFullSettings((next) => {
      const current = (next.writingStyleRules ?? []).find((r) => r.id === ruleId);
      latest.current(current ? appTargetKey(current) : null);
    });
  }, [isAppRule, ruleId]);
}

/** A text field that saves on Enter, on blur, and when its rule closes, bound to the target being edited. */
function RuleText({
  id,
  ruleId,
  isAppRule,
  value,
  targetKey,
  maxLength,
  placeholder,
  disabled,
  describedBy,
  problem,
  onType,
  onSave,
}: {
  id: string;
  ruleId: string;
  isAppRule?: boolean;
  value: string;
  targetKey: string;
  maxLength: number;
  placeholder?: string;
  disabled?: boolean;
  describedBy?: string;
  /** Why this text can't be saved, or null. */
  problem?: (text: string) => string | null;
  /** Every keystroke while editing, or null once committed. */
  onType?: (text: string | null) => void;
  onSave: (text: string) => void;
}) {
  const [draftState, setDraftState] = useState<TargetDraft>(null);
  const draftRef = useRef<TargetDraft>(null);
  const targetKeyRef = useRef(targetKey);
  const draft = matchingDraft(draftState, targetKey);
  const error = draft !== null && problem ? problem(draft) : null;
  const errorId = `${id}-err`;

  useClearDraftOnTargetChange(Boolean(isAppRule), ruleId, (nextTarget) => {
    if (draftRef.current && draftRef.current.targetKey !== nextTarget) {
      draftRef.current = null;
    }
    setDraftState((prev) => (prev && prev.targetKey !== nextTarget ? null : prev));
  });

  const commit = () => {
    const activeDraft = matchingDraft(draftRef.current, targetKeyRef.current);
    if (activeDraft === null || error) return;
    const text = activeDraft.trim();
    draftRef.current = null;
    setDraftState(null);
    onType?.(null);
    if (text !== value) onSave(text);
  };
  const latest = useRef(commit);
  useEffect(() => {
    targetKeyRef.current = targetKey;
    latest.current = commit;
  });
  useEffect(() => () => { latest.current(); }, []);

  return (
    <div className="wsr-text">
      <input
        id={id}
        className="ai-input"
        type="text"
        value={draft ?? value}
        maxLength={maxLength}
        placeholder={placeholder}
        disabled={disabled}
        aria-invalid={error ? true : undefined}
        aria-describedby={error ? errorId : describedBy}
        onChange={(e) => {
          const nextDraft = { text: e.target.value, targetKey };
          draftRef.current = nextDraft;
          setDraftState(nextDraft);
          onType?.(e.target.value);
        }}
        onBlur={commit}
        onKeyDown={(e) => { if (e.key === "Enter" && !e.nativeEvent.isComposing) commit(); }}
      />
      {error && <p className="field-err" id={errorId} role="alert">{error}</p>}
    </div>
  );
}

function Field({ label, htmlFor, children }: { label: string; htmlFor?: string; children: ReactNode }) {
  return (
    <div className="wsr-field">
      {htmlFor ? <label className="wsr-l" htmlFor={htmlFor}>{label}</label> : <span className="wsr-l">{label}</span>}
      <div className="wsr-c">{children}</div>
    </div>
  );
}

function previewFootnote(opts: { enabled: boolean; note: string; paused: string | null; contextPaused: boolean }): string | null {
  if (!opts.enabled) return "This rule is off, so none of this applies yet.";
  if (opts.contextPaused) {
    return "Saved for when app detection is on — currently paused, so dictations use the “Everything else” style instead.";
  }
  return opts.note && !opts.paused ? `AI cleanup also follows “${opts.note}”` : null;
}

function RulePreview({ rule, note, context, paused }: { rule: WritingStyleRule; note: string; context: RuleContext; paused: string | null }) {
  const { before, after } = rulePreview(rule, context.defaultPolish, context.autoPunctuationEnabled);
  const changed = before !== after;
  const contextPaused = Boolean(context.rulesPausedReason);
  const footnote = previewFootnote({ enabled: rule.enabled, note, paused, contextPaused });
  const afterLabel = contextPaused ? "When active" : changed ? "After" : "Example";
  return (
    <div className="wsr-preview" role="group" aria-label={contextPaused ? "Configured example (paused)" : "Example"}>
      {changed && (
        <>
          <span className="wsr-l">Before</span>
          <p className="wsr-before">{before}</p>
        </>
      )}
      <span className="wsr-l">{afterLabel}</span>
      <p className="wsr-after">{after}</p>
      {footnote && <p className="wsr-hint wsr-ai">{footnote}</p>}
    </div>
  );
}

interface RuleBodyProps {
  rule: WritingStyleRule;
  context: RuleContext;
  isTaken: (match: string) => boolean;
  onPatch: (patch: Partial<WritingStyleRule>) => void;
  onRemove: () => void;
}

/** What only app rules have: the app or site, its name, and a style of its own. */
function AppFields({ rule, targetKey, context, isTaken, onPatch }: Omit<RuleBodyProps, "onRemove"> & { targetKey: string }) {
  const uid = useId();
  const match = rule.appMatch ?? "";
  return (
    <>
      <Field label="App or site" htmlFor={`${uid}-match`}>
        <RuleText
          id={`${uid}-match`}
          ruleId={rule.id}
          isAppRule
          value={match}
          targetKey={targetKey}
          maxLength={MAX_MATCH}
          disabled={context.disabled}
          problem={(text) => {
            if (!text.trim()) return null;
            const cleaned = cleanMatch(text);
            if (!cleaned) return "Enter a valid website address or app name.";
            return isTaken(cleaned) ? "Another rule already covers this app or site." : null;
          }}
          onSave={(text) => {
            const next = cleanMatch(text);
            if (next) onPatch({ appMatch: next, ...(rule.label === match ? { label: next } : {}) });
          }}
        />
      </Field>
      <Field label="Name" htmlFor={`${uid}-label`}>
        <RuleText
          id={`${uid}-label`}
          ruleId={rule.id}
          isAppRule
          value={rule.label}
          targetKey={targetKey}
          maxLength={MAX_LABEL}
          disabled={context.disabled}
          onSave={(text) => onPatch({ label: text || match })}
        />
      </Field>
      <Field label="Writing style">
        <PresetSegmented
          label="Writing style"
          value={rule.polishLevel ?? "surface"}
          options={POLISH}
          disabled={context.disabled}
          onChange={(v) => onPatch({ polishLevel: v === "surface" ? null : v })}
        />
      </Field>
    </>
  );
}

function RuleBody({ rule, context, isTaken, onPatch, onRemove }: RuleBodyProps) {
  const uid = useId();
  const targetKey = appTargetKey(rule);
  // The example follows an active draft for the same target; when the target changes (e.g. rejected rename), clear it.
  const [noteDraft, setNoteDraft] = useState<TargetDraft>(null);
  const activeNoteDraft = matchingDraft(noteDraft, targetKey);
  const previewNote = (activeNoteDraft ?? rule.instruction).trim();
  const { disabled } = context;
  const paused = notePaused(rule, context.aiCleanupEnabled, context.defaultPolish);
  const periodIdle = context.autoPunctuationEnabled === false && rule.trailingPeriod !== "default";

  useClearDraftOnTargetChange(rule.scope === "app", rule.id, (nextTarget) => {
    setNoteDraft((prev) => (prev && prev.targetKey !== nextTarget ? null : prev));
  });

  return (
    <>
      {rule.scope === "app" && (
        <AppFields
          rule={rule}
          targetKey={targetKey}
          context={context}
          isTaken={isTaken}
          onPatch={(patch) => {
            if ("appMatch" in patch) setNoteDraft(null);
            onPatch(patch);
          }}
        />
      )}
      <Field label="Opening case">
        <PresetSegmented label="Opening case" value={rule.openingCase} options={OPENING} disabled={disabled} onChange={(v) => onPatch({ openingCase: v })} />
      </Field>
      <Field label="Trailing period">
        <PresetSegmented label="Trailing period" value={rule.trailingPeriod} options={PERIOD} disabled={disabled} onChange={(v) => onPatch({ trailingPeriod: v })} />
        {periodIdle && <p className="wsr-hint">Needs “Add punctuation” turned on.</p>}
      </Field>
      <Field label="Auto-bullets">
        <PresetSegmented label="Auto-bullets" value={rule.autoBullets} options={BULLETS} disabled={disabled} onChange={(v) => onPatch({ autoBullets: v })} />
      </Field>
      <Field label="AI cleanup note" htmlFor={`${uid}-note`}>
        <RuleText
          id={`${uid}-note`}
          ruleId={rule.id}
          isAppRule={rule.scope === "app"}
          value={rule.instruction}
          targetKey={targetKey}
          maxLength={MAX_NOTE}
          placeholder="e.g. Keep it punchy and casual; preserve Slack shorthands"
          disabled={disabled}
          describedBy={`${uid}-hint`}
          onType={(text) => setNoteDraft(text === null ? null : { text, targetKey })}
          onSave={(text) => onPatch({ instruction: text })}
        />
        <p className="wsr-hint" id={`${uid}-hint`}>
          {context.rulesPausedReason ? (
            <>
              <strong>Paused while app detection is off. </strong>
              Saved formatting, style, and AI note overrides don’t run until active app detection is available.
            </>
          ) : (
            <>
              {paused && <strong>{paused} </strong>}
              Formatting overrides run locally when the active app or site is detected. The AI note guides AI cleanup when AI cleanup is active.
            </>
          )}
        </p>
      </Field>
      <RulePreview rule={rule} note={previewNote} context={context} paused={paused} />
      {rule.scope === "app" && (
        <div className="wsr-foot">
          <button type="button" className="btn g sm" disabled={disabled} onClick={onRemove}>
            <Icons.trash />
            Remove rule
          </button>
        </div>
      )}
    </>
  );
}

const headId = (ruleId: string) => `wsr-head-${ruleId}`;
const ADD_ID = "wsr-add";

function RuleRow({ hint, open, onToggle, ...body }: RuleBodyProps & { hint?: string; open: boolean; onToggle: () => void }) {
  const { rule, context, onPatch } = body;
  const bodyId = useId();
  const showMatch = rule.scope === "app" && rule.appMatch !== rule.label;
  const rulesPaused = Boolean(context.rulesPausedReason);
  return (
    <div className={"wsr-rule" + (open ? " open" : "") + (rule.enabled && !rulesPaused ? "" : " off")} role="listitem">
      <div className="wsr-head">
        <button type="button" className="wsr-toggle" id={headId(rule.id)} aria-expanded={open} aria-controls={open ? bodyId : undefined} onClick={onToggle}>
          <span className="wsr-w">
            <span className="wsr-name">
              <b>{rule.label}</b>
              {showMatch && <span className="wsr-match">{rule.appMatch}</span>}
              {hint && <span className="wsr-where">{hint}</span>}
            </span>
            <span className="wsr-sum">{ruleSummary(rule, rulesPaused)}</span>
          </span>
          <span className="wsr-chev" aria-hidden="true"><Icons.chevDown /></span>
        </button>
        <Switch.Root
          className="sw"
          checked={rule.enabled}
          disabled={context.disabled}
          onCheckedChange={(enabled) => onPatch({ enabled })}
          aria-label={`${rule.label} rule`}
        >
          <Switch.Thumb className="sw-th" />
        </Switch.Root>
      </div>
      {open && <div className="wsr-body" id={bodyId}><RuleBody {...body} /></div>}
    </div>
  );
}

/** The last row of the app card: add any app or site, or pick a common one. */
function AddRule({ rules, full, disabled, onAdd, onCancel }: {
  rules: Rules;
  full: boolean;
  disabled?: boolean;
  onAdd: (match: string, label?: string) => void;
  onCancel: () => void;
}) {
  const uid = useId();
  const [form, setForm] = useState<{ match: string; label: string } | null>(null);
  const presets = APP_PRESETS.filter((p) => !findByMatch(rules, p.match));

  if (full) {
    return (
      <div className="wsr-add">
        <p className="wsr-hint">You’ve reached the limit of {MAX_APP_RULES} app rules. Remove one to add another.</p>
      </div>
    );
  }

  if (form) {
    const rawTrimmed = form.match.trim();
    const match = cleanMatch(form.match);
    const badUrl = Boolean(rawTrimmed && !match);
    const submit = (e: SubmitEvent) => {
      e.preventDefault();
      if (!match) return;
      onAdd(match, form.label);
      setForm(null);
    };
    return (
      <form className="wsr-add wsr-form" onSubmit={submit}>
        <label className="field" htmlFor={`${uid}-m`}>
          <span className="field-l">App or site</span>
          <input
            id={`${uid}-m`}
            className="ai-input"
            autoFocus
            maxLength={MAX_MATCH}
            aria-invalid={badUrl || undefined}
            aria-describedby={badUrl ? `${uid}-m-err` : undefined}
            value={form.match}
            placeholder={byPlatform("App name, bundle ID or linear.app", "App name, .exe or linear.app")}
            onChange={(e) => setForm({ ...form, match: e.target.value })}
          />
          {badUrl && <p className="field-err" id={`${uid}-m-err`} role="alert">Enter a valid website address or app name.</p>}
        </label>
        <label className="field" htmlFor={`${uid}-l`}>
          <span className="field-l">Name <span className="vocab-opt">(optional)</span></span>
          <input id={`${uid}-l`} className="ai-input" maxLength={MAX_LABEL} value={form.label} placeholder="Shown in this list" onChange={(e) => setForm({ ...form, label: e.target.value })} />
        </label>
        <div className="wsr-form-acts">
          <button type="submit" className="btn p" disabled={disabled || !match}>Add</button>
          <button type="button" className="btn g" onClick={() => { setForm(null); onCancel(); }}>Cancel</button>
        </div>
      </form>
    );
  }

  return (
    <div className="wsr-add">
      <button type="button" className="btn s sm" id={ADD_ID} disabled={disabled} onClick={() => setForm({ match: "", label: "" })}>
        <Icons.plus />
        Add app or site
      </button>
      {presets.length > 0 && (
        <div className="set-pills" role="group" aria-label="Quick add">
          {presets.map((p) => (
            <button key={p.match} type="button" className="set-pill" disabled={disabled} aria-label={`Add ${p.match}`} onClick={() => onAdd(p.match, p.label)}>
              {p.match}
            </button>
          ))}
        </div>
      )}
    </div>
  );
}

export function WritingStyleRules({
  rules: savedRules,
  onChange,
  onEdit,
  ...context
}: RuleContext & {
  rules: WritingStyleRule[];
  onChange?: SaveRules;
  onEdit?: EditRules;
}) {
  const [rules, edit] = useQueuedRules(savedRules, onChange, onEdit);
  const [openId, setOpenId] = useState<string | null>(null);
  const focusNext = useRef<string | null>(null);

  // Adding or removing a rule replaces the control that had focus, so hand focus on.
  useEffect(() => {
    const target = focusNext.current ? document.getElementById(focusNext.current) : null;
    if (!target) return;
    focusNext.current = null;
    target.focus();
  });

  const add = (match: string, label?: string) => {
    const normalizedMatch = cleanMatch(match);
    if (!normalizedMatch) return;
    const existing = findByMatch(rules, normalizedMatch);
    const rule = existing ?? appRule(normalizedMatch, label);
    if (!existing) edit((all) => addAppRule(all, rule));
    focusNext.current = headId(rule.id);
    setOpenId(rule.id);
  };

  const appRules = rules.filter((r) => r.scope === "app");
  const row = (rule: WritingStyleRule, hint?: string) => (
    <RuleRow
      key={rule.id}
      rule={rule}
      hint={hint}
      context={context}
      open={openId === rule.id}
      onToggle={() => setOpenId(openId === rule.id ? null : rule.id)}
      isTaken={(match) => Boolean(findByMatch(rules, match, rule.id))}
      onPatch={(patch) => edit((all) => patchRule(all, rule, patch))}
      onRemove={() => {
        focusNext.current = ADD_ID;
        setOpenId(null);
        edit((all) => removeRule(all, rule));
      }}
    />
  );

  return (
    <div className="wsr">
      {context.rulesPausedReason && <p className="wsr-paused" role="status">{context.rulesPausedReason}</p>}
      <div className="wsr-group">
        <h3 className="wsr-h">By surface</h3>
        <div className="set-card sl-card">
          <div className="set-flush" role="list">{SURFACES.map((s) => row(surfaceRule(rules, s), byPlatform(s.hint, s.winHint ?? s.hint)))}</div>
        </div>
      </div>
      <div className="wsr-group">
        <h3 className="wsr-h">By app or site</h3>
        <p className="sl-sec-sub">Replaces the surface rule while that app or site is in front.</p>
        <div className="set-card sl-card">
          {appRules.length > 0 && <div className="set-flush" role="list">{appRules.map((r) => row(r))}</div>}
          <div className="set-flush">
            <AddRule
              rules={rules}
              full={appRules.length >= MAX_APP_RULES}
              disabled={context.disabled}
              onAdd={add}
              onCancel={() => { focusNext.current = ADD_ID; setOpenId(null); }}
            />
          </div>
        </div>
      </div>
    </div>
  );
}
