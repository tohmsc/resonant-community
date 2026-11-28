import { useCallback, useEffect, useMemo, useState } from "react";
import { call, type DictionaryEntry } from "../bridge";
import { Icons } from "../components/Icons";
import { SettingsHead } from "./Settings";
import "../screens.css";

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

function TrashGlyph() {
  return (
    <svg className="ico" viewBox="0 0 16 16" width={14} height={14} fill="none" stroke="currentColor"
      strokeWidth={1.4} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d="M2.8 4.5h10.4M6 4.5V3a.8.8 0 0 1 .8-.8h2.4a.8.8 0 0 1 .8.8v1.5M4.5 4.5l.6 8.3a1 1 0 0 0 1 .9h3.8a1 1 0 0 0 1-.9l.6-8.3" />
    </svg>
  );
}

/** Settings › Vocabulary. */
export function VocabularyScreen({ onBack }: { onBack?: () => void } = {}) {
  const [entries, setEntries] = useState<DictionaryEntry[] | null>(null);
  const [written, setWritten] = useState("");
  const [spoken, setSpoken] = useState("");
  const [query, setQuery] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [deletingId, setDeletingId] = useState<string | null>(null);
  const [formError, setFormError] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const load = useCallback(() => {
    return call("dictionary.list")
      .then((list) => {
        setEntries(list);
        setError(null);
      })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  const handleAdd = async (e: React.FormEvent) => {
    e.preventDefault();
    const w = written.trim();
    const sp = spoken.trim();
    if (!w) {
      setFormError("Enter the written form you want Resonant to use.");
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

  const totalCount = entries?.length ?? 0;

  return (
    <section className="col set-page">
      <SettingsHead
        title="Vocabulary"
        count={entries ? `${totalCount} ${totalCount === 1 ? "word" : "words"}` : undefined}
        sub="Teach Resonant names, acronyms, and terms so dictation and meetings spell them right."
        onBack={onBack}
      />

      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={load}>Retry</button>
        </div>
      )}

      <form className="vocab-form" noValidate onSubmit={handleAdd}>
        <div className="vocab-form-grid">
          <label className="field">
            <span className="field-l">Written form</span>
            <input
              type="text"
              value={written}
              onChange={(e) => {
                setWritten(e.target.value);
                setFormError(null);
              }}
              placeholder="Resonant, PostgreSQL, Nik Weber…"
              disabled={submitting}
              aria-invalid={!!formError}
              aria-describedby={formError ? "vocab-form-err" : undefined}
            />
          </label>

          <label className="field">
            <span className="field-l">When I say (optional)</span>
            <input
              type="text"
              value={spoken}
              onChange={(e) => setSpoken(e.target.value)}
              placeholder="postgres, nick weber…"
              disabled={submitting}
            />
          </label>

          <button className="btn p" type="submit" disabled={submitting}>
            <Icons.plus />
            {submitting ? "Adding…" : "Add word"}
          </button>
        </div>
        {formError && (
          <p className="field-err" id="vocab-form-err" role="alert">
            {formError}
          </p>
        )}
      </form>

      <div className="vocab-bar">
        <label className="search vocab-search">
          <Icons.search />
          <input
            type="text"
            placeholder="Filter vocabulary"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            aria-label="Filter vocabulary"
          />
        </label>
        {entries && (
          <span className="vocab-count">
            {query.trim()
              ? `${filtered.length} of ${totalCount}`
              : `${totalCount} ${totalCount === 1 ? "entry" : "entries"}`}
          </span>
        )}
      </div>

      {entries === null && !error && <div className="empty">Loading vocabulary…</div>}

      {entries !== null && filtered.length === 0 && (
        <div className="empty">
          {query.trim()
            ? <>Nothing matches “{query.trim()}”.</>
            : <>No custom vocabulary yet. Add names, products, or jargon above.</>}
        </div>
      )}

      {filtered.length > 0 && (
        <div className="vocab-list" role="list">
          {filtered.map((entry) => {
            const hasSpoken = Boolean(entry.spoken && entry.spoken.trim() && entry.spoken.trim() !== entry.written.trim());
            const isDeleting = deletingId === entry.id;
            return (
              <div key={entry.id} className="vocab-row" role="listitem">
                <div className="vocab-main">
                  <span className="vocab-written">{entry.written}</span>
                  {hasSpoken && (
                    <span className="vocab-spoken">← {entry.spoken}</span>
                  )}
                  {entry.autoLearned && (
                    <span className="vocab-auto" title="Learned automatically from your edits">
                      Auto
                    </span>
                  )}
                </div>
                <button
                  type="button"
                  className="vocab-del"
                  disabled={isDeleting}
                  onClick={() => handleDelete(entry.id)}
                  aria-label={`Delete ${entry.written}`}
                  title={`Delete ${entry.written}`}
                >
                  <TrashGlyph />
                </button>
              </div>
            );
          })}
        </div>
      )}
    </section>
  );
}
