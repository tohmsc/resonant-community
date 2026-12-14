import { useState } from "react";
import { clearIdentityNotice, runIdentityUndo, unmergeAliasWithUndo, useIdentityNotice } from "../personIdentity";
import { Icons } from "./Icons";
import "./person-merge.css";

/** Merged alias emails / keys as pills, each with a 0 ms-tooltip Unmerge button. */
export function AliasPills({
  primaryKey,
  name,
  aliases,
  label = "Also",
}: {
  primaryKey: string;
  name: string;
  aliases: string[];
  label?: string;
}) {
  const [busyKey, setBusyKey] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  if (aliases.length === 0) return null;

  const unmerge = async (alias: string) => {
    if (busyKey) return;
    setBusyKey(alias);
    setError(null);
    try {
      await unmergeAliasWithUndo(primaryKey, alias, name);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusyKey(null);
    }
  };

  return (
    <div className="pm-aliases">
      {label && <span className="pm-aliases-l">{label}</span>}
      {aliases.map((alias) => (
        <span key={alias} className={"pm-alias" + (busyKey === alias ? " busy" : "")}>
          <span className="pm-alias-t">{alias}</span>
          <button
            type="button"
            className="pm-alias-x"
            aria-label={`Unmerge ${alias}`}
            data-tip={`Unmerge ${alias}`}
            disabled={busyKey !== null}
            onClick={() => void unmerge(alias)}
          >
            <Icons.x />
          </button>
        </span>
      ))}
      {error && <span className="pm-aliases-err" role="alert">{error}</span>}
    </div>
  );
}

/** Inline status line for the latest merge / unmerge, with Undo. */
export function IdentityNoticeBanner({ className }: { className?: string }) {
  const notice = useIdentityNotice();
  const [busy, setBusy] = useState(false);
  if (!notice) return null;
  const undo = notice.undo;
  return (
    <div className={"pm-notice" + (notice.error ? " err" : "") + (className ? ` ${className}` : "")} role="status">
      {!notice.error && <Icons.check />}
      <span className="pm-notice-t">{notice.error ?? notice.label}</span>
      {undo && !notice.error && (
        <button
          type="button"
          className="md-link"
          disabled={busy}
          onClick={() => {
            setBusy(true);
            void runIdentityUndo(notice).finally(() => setBusy(false));
          }}
        >
          {busy ? "Undoing…" : "Undo"}
        </button>
      )}
      <button type="button" className="pm-notice-x" aria-label="Dismiss" data-tip="Dismiss" onClick={clearIdentityNotice}>
        <Icons.x />
      </button>
    </div>
  );
}
