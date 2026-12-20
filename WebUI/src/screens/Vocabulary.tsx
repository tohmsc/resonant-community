import { type Dispatch, type FormEvent, type ReactNode, type SetStateAction, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import {
  call,
  type DictionaryEntry,
  type PersonalizationFormatPreferenceDTO,
  type PersonalizationStatus,
} from "../bridge";
import { Icons } from "../components/Icons";
import { ResetLearned } from "../components/ResetLearned";
import { SettingsHead } from "./Settings";
import "../screens.css";
import { SettingsSection } from "../components/SettingsLayout";

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

/** Generic types ("Term") add nothing next to the word itself, so only specific kinds get a label. */
const ENTITY_TYPE_LABELS: Record<string, string> = {
  personName: "Person",
  personHandle: "Handle",
  emailAddress: "Email",
  organization: "Organization",
  appName: "App",
  siteDomain: "Website",
  chatChannel: "Channel",
  chatThread: "Thread",
  fileName: "File",
  filePath: "Path",
  repoName: "Repo",
  codeSymbol: "Code",
  ticketID: "Ticket",
  documentTitle: "Document",
  taskTitle: "Task",
  url: "Link",
};

const entityTypeLabel = (raw: string): string | null => ENTITY_TYPE_LABELS[raw] ?? null;

const PHONE_STYLE_EXAMPLES: Record<string, string> = {
  parenthesized: "(555) 123-4567",
  dotted: "555.123.4567",
  hyphenated: "555-123-4567",
  spaced: "555 123 4567",
  plain: "5551234567",
};

const humanize = (raw: string) =>
  raw
    .replace(/_/g, " ")
    .replace(/([a-z])([A-Z])/g, "$1 $2")
    .toLowerCase()
    .replace(/^./, (c) => c.toUpperCase());

/** A formatting rule as a plain sentence: text before the value, the value, text after it. */
function formatRuleParts(fp: PersonalizationFormatPreferenceDTO): [string, string, string] {
  const scoped = fp.scope && fp.scope !== "global" ? ` in ${fp.scope}` : "";
  switch (fp.category) {
    case "wordCasing":
      return ["Always write ", fp.preferredValue, scoped];
    case "emailCasing":
      // One exact address (matched case-insensitively), not a rule for every address.
      return ["Always write ", fp.preferredValue, scoped];
    case "phoneStyle":
      return ["Write phone numbers like ", PHONE_STYLE_EXAMPLES[fp.preferredValue] ?? fp.preferredValue, scoped];
    case "urlExpansionRevert":
      return ["Write ", fp.preferredValue, scoped ? `, not ${fp.scope}` : ", not as a link"];
    default:
      return [`${humanize(fp.category)}: `, fp.preferredValue, scoped];
  }
}

const matchesFormatRuleQuery = (fp: PersonalizationFormatPreferenceDTO, q: string) =>
  formatRuleParts(fp).join("").toLowerCase().includes(q) ||
  fp.preferredValue.toLowerCase().includes(q) ||
  fp.scope.toLowerCase().includes(q);

const matchesEntityQuery = (value: string, type: string, q: string) =>
  value.toLowerCase().includes(q) || (entityTypeLabel(type)?.toLowerCase().includes(q) ?? false);

/** Show the filter only once there is enough to filter. */
const FILTER_THRESHOLD = 8;
const NOT_USED_TIP = "Resonant starts using this once it has seen the same fix enough times.";

function FormatRuleText({ fp }: { fp: PersonalizationFormatPreferenceDTO }) {
  const [before, value, after] = formatRuleParts(fp);
  return (
    <span className="vocab-rule">
      {before}
      <span className="vocab-written">{value}</span>
      {after}
    </span>
  );
}

function NotUsedYet() {
  return (
    <span className="vocab-badge-muted" data-tip={NOT_USED_TIP} tabIndex={0}>
      Not used yet<span className="sr-only">. {NOT_USED_TIP}</span>
    </span>
  );
}

function TurnedOff({
  count,
  open,
  forceOpen = false,
  onToggle,
  children,
}: {
  count: number;
  open: boolean;
  /** While filtering, matches are always shown so a hit is never hidden behind the toggle. */
  forceOpen?: boolean;
  onToggle: () => void;
  children: ReactNode;
}) {
  if (count === 0) return null;
  if (forceOpen) {
    return (
      <div className="vocab-disclosure">
        <span className="vocab-disclosure-label">Turned off ({count})</span>
        {children}
      </div>
    );
  }
  return (
    <div className="vocab-disclosure">
      <button type="button" className="vocab-disclosure-toggle" aria-expanded={open} onClick={onToggle}>
        <span className={"vocab-disclosure-chev" + (open ? " open" : "")}>
          <Icons.chev />
        </span>
        <span>Turned off ({count})</span>
      </button>
      {open && children}
    </div>
  );
}

/** Settings › Vocabulary. */
export function VocabularyScreen({
  onBack,
  embedded = false,
  initialAnchor,
}: {
  onBack?: () => void;
  embedded?: boolean;
  initialAnchor?: string | null;
} = {}) {
  const [autoLearn, setAutoLearn] = useState<boolean | null>(null);
  const [entries, setEntries] = useState<DictionaryEntry[] | null>(null);
  const [pers, setPers] = useState<PersonalizationStatus | null>(null);
  const [written, setWritten] = useState("");
  const [spoken, setSpoken] = useState("");
  const [query, setQuery] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [deletingId, setDeletingId] = useState<string | null>(null);
  const [togglingLearnedIds, setTogglingLearnedIds] = useState<Set<string>>(() => new Set());
  const [togglingRuleIds, setTogglingRuleIds] = useState<Set<string>>(() => new Set());
  const [showTurnedOff, setShowTurnedOff] = useState(false);
  const [showTurnedOffRules, setShowTurnedOffRules] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [settingsError, setSettingsError] = useState(false);
  const persRequestSeqRef = useRef(0);
  const resettingRef = useRef(false);
  const pendingToggleCountRef = useRef(0);
  const persMutationChainRef = useRef<Promise<void>>(Promise.resolve());
  const pendingRowKeysRef = useRef<Set<string>>(new Set());

  const load = useCallback(() => {
    const seq = pendingToggleCountRef.current === 0 && !resettingRef.current ? ++persRequestSeqRef.current : -1;
    return Promise.all([call("dictionary.list"), call("personalization.status")])
      .then(([list, personalization]) => {
        setEntries(list);
        if (seq !== persRequestSeqRef.current || pendingToggleCountRef.current > 0 || resettingRef.current) return;
        setPers(personalization);
        setError(null);
      })
      .catch((e) => {
        if (seq !== persRequestSeqRef.current || pendingToggleCountRef.current > 0 || resettingRef.current) return;
        setError(errorText(e));
      });
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  const loadSettings = useCallback(() => {
    setSettingsError(false);
    return call("settings.full")
      .then((st) => setAutoLearn(st.autoLearnVocabularyEnabled !== false))
      .catch(() => {
        setAutoLearn(null);
        setSettingsError(true);
      });
  }, []);

  useEffect(() => {
    loadSettings();
  }, [loadSettings]);

  const toggleAutoLearn = async (v: boolean) => {
    const prev = autoLearn;
    setAutoLearn(v);
    try {
      const next = await call("settings.update", { patch: { autoLearnVocabularyEnabled: v } });
      setAutoLearn(next.autoLearnVocabularyEnabled ?? v);
    } catch (err) {
      setAutoLearn(prev);
      setError(errorText(err));
    }
  };

  const hasPers = Boolean(pers);

  useEffect(() => {
    if (!initialAnchor) return;
    const el = document.getElementById(initialAnchor);
    el?.scrollIntoView({ behavior: "smooth", block: "start" });
  }, [initialAnchor, hasPers]);

  const handleAdd = async (e: FormEvent) => {
    e.preventDefault();
    const w = written.trim();
    const sp = spoken.trim();
    if (!w) {
      setFormError("Enter a word or name.");
      return;
    }
    setSubmitting(true);
    setFormError(null);
    setError(null);
    try {
      const next = await call("dictionary.add", sp ? { spoken: sp, written: w } : { written: w });
      setEntries(next);
      setWritten("");
      setSpoken("");
    } catch (err) {
      setFormError(errorText(err));
    } finally {
      setSubmitting(false);
    }
  };

  const handleDelete = async (id: string) => {
    setDeletingId(id);
    setError(null);
    try {
      const next = await call("dictionary.delete", { id });
      setEntries(next);
    } catch (err) {
      setError(errorText(err));
    } finally {
      setDeletingId((curr) => (curr === id ? null : curr));
    }
  };

  const runPersonalizationToggle = async (
    key: string,
    id: string,
    setPendingIds: Dispatch<SetStateAction<Set<string>>>,
    request: () => Promise<PersonalizationStatus>,
    onApplied?: () => void,
  ): Promise<void> => {
    if (resettingRef.current || pendingRowKeysRef.current.has(key)) return;
    const startingFreshBatch = pendingToggleCountRef.current === 0;
    pendingRowKeysRef.current.add(key);
    pendingToggleCountRef.current += 1;
    setPendingIds((prev) => {
      const next = new Set(prev);
      next.add(id);
      return next;
    });
    if (startingFreshBatch) {
      setError(null);
    }
    const run = async () => {
      const seq = ++persRequestSeqRef.current;
      try {
        const next = await request();
        if (seq === persRequestSeqRef.current) {
          setPers(next);
          onApplied?.();
        }
      } catch (err) {
        if (seq === persRequestSeqRef.current) {
          setError(errorText(err));
        }
      } finally {
        pendingRowKeysRef.current.delete(key);
        pendingToggleCountRef.current = Math.max(0, pendingToggleCountRef.current - 1);
        setPendingIds((prev) => {
          if (!prev.has(id)) return prev;
          const next = new Set(prev);
          next.delete(id);
          return next;
        });
      }
    };
    const chained = persMutationChainRef.current.then(run, run);
    persMutationChainRef.current = chained;
    await chained;
  };

  const handleToggleLearned = (id: string, isSuppressed: boolean) =>
    runPersonalizationToggle(
      `entity:${id}`,
      id,
      setTogglingLearnedIds,
      () =>
        call("personalization.toggleEntity", {
          id,
          action: "suppress",
          isSuppressed,
        }),
      isSuppressed ? () => setShowTurnedOff(true) : undefined,
    );

  const handleToggleFormatRule = (id: string, isSuppressed: boolean) =>
    runPersonalizationToggle(
      `rule:${id}`,
      id,
      setTogglingRuleIds,
      () =>
        call("personalization.togglePreference", {
          id,
          isSuppressed,
        }),
      isSuppressed ? () => setShowTurnedOffRules(true) : undefined,
    );

  const handleReset = async () => {
    if (resettingRef.current || pendingToggleCountRef.current > 0) return;
    resettingRef.current = true;
    const seq = ++persRequestSeqRef.current;
    setTogglingLearnedIds((prev) => new Set(prev).add("reset"));
    setError(null);
    let resetFailed = false;
    try {
      const next = await call("personalization.reset");
      if (seq === persRequestSeqRef.current) {
        setPers(next);
      }
    } catch (err) {
      resetFailed = true;
      if (seq === persRequestSeqRef.current) {
        setError(errorText(err));
      }
    }
    try {
      const refreshed = await call("personalization.status");
      if (seq === persRequestSeqRef.current) {
        setPers(refreshed);
      }
    } catch (refreshErr) {
      if (!resetFailed && seq === persRequestSeqRef.current) {
        setError(errorText(refreshErr));
      }
    } finally {
      resettingRef.current = false;
      setTogglingLearnedIds((prev) => {
        if (!prev.has("reset")) return prev;
        const next = new Set(prev);
        next.delete("reset");
        return next;
      });
    }
  };

  const isResetting = togglingLearnedIds.has("reset");
  const hasPendingPersonalizationMutation = togglingLearnedIds.size > 0 || togglingRuleIds.size > 0;

  const filtered = useMemo(() => {
    const list = entries ?? [];
    const q = query.trim().toLowerCase();
    if (!q) return list;
    return list.filter(
      (item) =>
        item.written.toLowerCase().includes(q) ||
        item.spoken.toLowerCase().includes(q),
    );
  }, [entries, query]);

  const activeLearned = useMemo(() => {
    const list = (pers?.entities ?? []).filter((ent) => !ent.isSuppressed);
    const q = query.trim().toLowerCase();
    return q ? list.filter((ent) => matchesEntityQuery(ent.value, ent.type, q)) : list;
  }, [pers, query]);

  const suppressedLearned = useMemo(() => {
    const list = (pers?.entities ?? []).filter((ent) => ent.isSuppressed);
    const q = query.trim().toLowerCase();
    return q ? list.filter((ent) => matchesEntityQuery(ent.value, ent.type, q)) : list;
  }, [pers, query]);

  const activeFormatRules = useMemo(() => {
    const list = (pers?.formatPreferences ?? []).filter((fp) => !fp.isSuppressed);
    const q = query.trim().toLowerCase();
    if (!q) return list;
    return list.filter((fp) => matchesFormatRuleQuery(fp, q));
  }, [pers, query]);

  const suppressedFormatRules = useMemo(() => {
    const list = (pers?.formatPreferences ?? []).filter((fp) => fp.isSuppressed);
    const q = query.trim().toLowerCase();
    if (!q) return list;
    return list.filter((fp) => matchesFormatRuleQuery(fp, q));
  }, [pers, query]);

  const totalCount = entries?.length ?? 0;
  const learnedTermsTotal = pers?.entities.length ?? 0;
  const learnedRulesTotal = pers?.formatPreferences.length ?? 0;
  // Correction events and style profiles live in personalization too, and reset clears them.
  const hasLearned =
    learnedTermsTotal
    + learnedRulesTotal
    + (pers?.eligibleHabitsCount ?? 0)
    + (pers?.correctionEventsCount ?? 0)
    + (pers?.styles.length ?? 0)
    > 0;
  const q = query.trim();
  const showFilter = Boolean(q) || totalCount + learnedTermsTotal + learnedRulesTotal > FILTER_THRESHOLD;
  const wordsLabel = (n: number) => `${n} ${n === 1 ? "word" : "words"}`;

  return (
    <section className={embedded ? "set-embed" : "col set-page"}>
      {!embedded && (
        <SettingsHead
          title="Vocabulary"
          count={entries ? wordsLabel(totalCount) : undefined}
          sub="Teach Resonant names, acronyms, and terms so dictation and meetings spell them right."
          onBack={onBack}
        />
      )}

      <div className="vocab">
        {error && (
          <div className="scr-err" role="alert">
            <span>{error}</span>
            <button className="btn g sm" type="button" onClick={load}>Retry</button>
          </div>
        )}

        {showFilter && (
          <label className="search vocab-search">
            <Icons.search />
            <input
              type="text"
              placeholder="Filter words and rules"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              aria-label="Filter words and rules"
            />
          </label>
        )}

        <SettingsSection title="Your words" description={<>Names and terms Resonant should always spell your way.</>} action={<>{entries && totalCount > 0 && (
              <span className="vocab-count">
                {q ? `${filtered.length} of ${totalCount}` : wordsLabel(totalCount)}
              </span>
            )}</>} cardClassName="vocab-card">

          <form className="vocab-form" noValidate onSubmit={handleAdd}>
            <label className="field">
              <span className="field-l">Word or name</span>
              <input
                type="text"
                value={written}
                onChange={(e) => {
                  setWritten(e.target.value);
                  setFormError(null);
                }}
                placeholder="e.g. PostgreSQL"
                disabled={submitting}
                aria-invalid={!!formError}
                aria-describedby={formError ? "vocab-form-err" : undefined}
              />
            </label>
            <label className="field">
              <span className="field-l">Sounds like <span className="vocab-opt">(optional)</span></span>
              <input
                type="text"
                value={spoken}
                onChange={(e) => setSpoken(e.target.value)}
                placeholder="e.g. postgres"
                disabled={submitting}
              />
            </label>
            <button className="btn p" type="submit" disabled={submitting}>
              <Icons.plus />
              {submitting ? "Adding…" : "Add"}
            </button>
          </form>
          {formError && (
            <p className="field-err" id="vocab-form-err" role="alert">
              {formError}
            </p>
          )}

          {entries === null && !error && <p className="vocab-empty">Loading…</p>}
          {entries !== null && q && filtered.length === 0 && totalCount > 0 && (
            <p className="vocab-empty">No words match “{q}”.</p>
          )}

          {filtered.length > 0 && (
            <div className="vocab-list" role="list">
              {filtered.map((entry) => {
                const spokenText = entry.spoken?.trim() ?? "";
                const hasSpoken = Boolean(spokenText) && spokenText !== entry.written.trim();
                return (
                  <div key={entry.id} className="vocab-row" role="listitem">
                    <div className="vocab-main">
                      <span className="vocab-written">{entry.written}</span>
                      {hasSpoken && <span className="vocab-meta">when you say “{spokenText}”</span>}
                      {entry.autoLearned && <span className="vocab-meta">Added automatically</span>}
                    </div>
                    <button
                      type="button"
                      className="vocab-del"
                      disabled={deletingId === entry.id}
                      onClick={() => handleDelete(entry.id)}
                      aria-label={`Remove ${entry.written}`}
                      title={`Remove ${entry.written}`}
                    >
                      <Icons.trash />
                    </button>
                  </div>
                );
              })}
            </div>
          )}
        </SettingsSection>

        <SettingsSection title="Learned from your edits" action={<><Switch.Root
              className="sw"
              checked={autoLearn === true}
              disabled={autoLearn === null}
              onCheckedChange={(v) => void toggleAutoLearn(v)}
              aria-label="Learn from your edits"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root></>} id="learned-terms" cardClassName="vocab-card">
          {settingsError ? (
            <p className="set-card-desc">
              Couldn’t load this setting.{" "}
              <button className="vocab-link" type="button" onClick={() => void loadSettings()}>Try again</button>
            </p>
          ) : (
            <p className="set-card-desc">
              {autoLearn === false
                ? "Off. Resonant won’t learn new words or formatting from your edits. What it already learned below keeps working; turn off anything you don’t want."
                : "When you fix a word or its formatting (like iPhone) right after dictating, Resonant remembers it for next time."}
            </p>
          )}

          {pers === null && !error && <p className="vocab-empty">Loading…</p>}
          {pers !== null && !hasLearned && (
            <p className="vocab-empty">Nothing learned yet.</p>
          )}
          {pers !== null && learnedTermsTotal + learnedRulesTotal === 0 && hasLearned && (
            <p className="vocab-empty">No learned words or formatting rules yet. Saved edit history can still be cleared below.</p>
          )}

          {learnedTermsTotal > 0 && (
            <div className="vocab-group">
              <div className="vocab-group-h">
                <span>Words</span>
                <span className="vocab-count">{activeLearned.length}</span>
              </div>
              {activeLearned.length === 0 ? (
                q && suppressedLearned.length > 0 ? null : (
                  <p className="vocab-empty">{q ? <>No learned words match “{q}”.</> : <>None in use.</>}</p>
                )
              ) : (
                <div className="vocab-list" role="list">
                  {activeLearned.map((ent) => (
                    <div key={ent.id} className="vocab-row" role="listitem">
                      <div className="vocab-main">
                        <span className="vocab-written">{ent.value}</span>
                        {entityTypeLabel(ent.type) && <span className="vocab-meta">{entityTypeLabel(ent.type)}</span>}
                        {ent.eligibility === "learning" && <NotUsedYet />}
                      </div>
                      <button
                        type="button"
                        className="btn g sm"
                        disabled={isResetting || togglingLearnedIds.has(ent.id)}
                        onClick={() => handleToggleLearned(ent.id, true)}
                      >
                        Turn off
                      </button>
                    </div>
                  ))}
                </div>
              )}
              <TurnedOff count={suppressedLearned.length} open={showTurnedOff} forceOpen={Boolean(q)} onToggle={() => setShowTurnedOff((v) => !v)}>
                <div className="vocab-list" role="list">
                  {suppressedLearned.map((ent) => (
                    <div key={ent.id} className="vocab-row off" role="listitem">
                      <div className="vocab-main">
                        <span className="vocab-written">{ent.value}</span>
                        {entityTypeLabel(ent.type) && <span className="vocab-meta">{entityTypeLabel(ent.type)}</span>}
                      </div>
                      <button
                        type="button"
                        className="btn s sm"
                        disabled={isResetting || togglingLearnedIds.has(ent.id)}
                        onClick={() => handleToggleLearned(ent.id, false)}
                      >
                        Restore
                      </button>
                    </div>
                  ))}
                </div>
              </TurnedOff>
            </div>
          )}

          {learnedRulesTotal > 0 && (
            <div className="vocab-group" id="learned-formatting-rules">
              <div className="vocab-group-h">
                <span>Formatting</span>
                <span className="vocab-count">{activeFormatRules.length}</span>
              </div>
              {activeFormatRules.length === 0 ? (
                q && suppressedFormatRules.length > 0 ? null : (
                  <p className="vocab-empty">{q ? <>No formatting rules match “{q}”.</> : <>None in use.</>}</p>
                )
              ) : (
                <div className="vocab-list" role="list">
                  {activeFormatRules.map((fp) => (
                    <div key={fp.id} className="vocab-row" role="listitem">
                      <div className="vocab-main">
                        <FormatRuleText fp={fp} />
                        {fp.eligibility === "learning" && <NotUsedYet />}
                      </div>
                      <button
                        type="button"
                        className="btn g sm"
                        disabled={isResetting || togglingRuleIds.has(fp.id)}
                        onClick={() => handleToggleFormatRule(fp.id, true)}
                      >
                        Turn off
                      </button>
                    </div>
                  ))}
                </div>
              )}
              <TurnedOff
                count={suppressedFormatRules.length}
                open={showTurnedOffRules}
                forceOpen={Boolean(q)}
                onToggle={() => setShowTurnedOffRules((v) => !v)}
              >
                <div className="vocab-list" role="list">
                  {suppressedFormatRules.map((fp) => (
                    <div key={fp.id} className="vocab-row off" role="listitem">
                      <div className="vocab-main">
                        <FormatRuleText fp={fp} />
                      </div>
                      <button
                        type="button"
                        className="btn s sm"
                        disabled={isResetting || togglingRuleIds.has(fp.id)}
                        onClick={() => handleToggleFormatRule(fp.id, false)}
                      >
                        Restore
                      </button>
                    </div>
                  ))}
                </div>
              </TurnedOff>
            </div>
          )}

          {hasLearned && <ResetLearned onReset={handleReset} disabled={hasPendingPersonalizationMutation} />}
        </SettingsSection>
      </div>
    </section>
  );
}
