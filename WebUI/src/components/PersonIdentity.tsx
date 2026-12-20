import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  dismissIdentityNotice,
  getIdentityNoticeRemainingMs,
  identityNoticeMatchesPerson,
  pauseIdentityNoticeTimer,
  resumeIdentityNoticeTimer,
  runIdentityUndo,
  unmergeAliasWithUndo,
  useIdentityNotice,
  type IdentityNotice,
  type IdentityNoticeSurface,
} from "../personIdentity";
import { Icons } from "./Icons";
import "./person-merge.css";

/** Merged alias emails / keys as pills, each with a 0 ms-tooltip Unmerge button. */
export function AliasPills({
  primaryKey,
  name,
  aliases,
  label = "Also",
  surface,
}: {
  primaryKey: string;
  name: string;
  aliases: string[];
  label?: string;
  surface?: IdentityNoticeSurface;
}) {
  const [busyKey, setBusyKey] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  if (aliases.length === 0) return null;

  const unmerge = async (alias: string) => {
    if (busyKey) return;
    setBusyKey(alias);
    setError(null);
    try {
      await unmergeAliasWithUndo(primaryKey, alias, name, surface ? { surface } : undefined);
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

function undoButtonLabel(busy: boolean, error: string | null | undefined): string {
  if (busy) return "Undoing…";
  return error ? "Retry" : "Undo";
}

function CountdownBar({ noticeId, durationMs }: { noticeId: number; durationMs: number }) {
  const elapsedMs = useMemo(
    () => Math.max(0, durationMs - getIdentityNoticeRemainingMs(noticeId)),
    [noticeId, durationMs],
  );
  return (
    <span
      className="pm-count"
      style={{ animationDuration: `${durationMs}ms`, animationDelay: elapsedMs > 0 ? `-${elapsedMs}ms` : "0ms" }}
      aria-hidden="true"
    />
  );
}

/** What a finished merge, unmerge or dismissal says: check, message, Undo,
 *  Dismiss, and a hairline counting down to auto-close. Fills its shell (the
 *  inline banner or the morphed merge card), which owns the surface and the
 *  collapse. The countdown holds while the row is hovered, focused or undoing. */
export function IdentityNoticeRow({ notice }: { notice: IdentityNotice }) {
  const busy = notice.undoing;
  const row = useRef<HTMLDivElement>(null);
  const hovered = useRef(false);

  const syncHold = useCallback(() => {
    const focused = row.current !== null && row.current.contains(document.activeElement);
    if (busy || hovered.current || focused) pauseIdentityNoticeTimer();
    else resumeIdentityNoticeTimer();
  }, [busy]);

  // A new notice or a failed Undo re-arms the store's timer, so hold it again
  // if the pointer or focus never left.
  useEffect(() => syncHold(), [syncHold, notice.id, notice.error, notice.undoing]);
  // Leaving the screen while hovered must not leave the timer paused.
  useEffect(() => () => resumeIdentityNoticeTimer(), []);

  return (
    <div
      ref={row}
      className={"pm-row" + (notice.error ? " err" : "") + (busy ? " paused" : "")}
      onMouseEnter={() => { hovered.current = true; syncHold(); }}
      onMouseLeave={() => { hovered.current = false; syncHold(); }}
      onFocus={pauseIdentityNoticeTimer}
      onBlur={(e) => {
        if (!e.currentTarget.contains(e.relatedTarget) && !hovered.current && !busy) resumeIdentityNoticeTimer();
      }}
    >
      <div className="pm-row-in">
        {!notice.error && <span key={notice.id} className="pm-badge" aria-hidden="true"><Icons.check /></span>}
        <span className="pm-row-t" role="status"><span key={notice.id}>{notice.error ?? notice.label}</span></span>
        {notice.undo && (
          <button type="button" className="md-link pm-undo" disabled={busy} onClick={() => void runIdentityUndo(notice)}>
            {undoButtonLabel(busy, notice.error)}
          </button>
        )}
        <button type="button" className="pm-notice-x" aria-label="Dismiss" data-tip="Dismiss" disabled={busy} onClick={() => dismissIdentityNotice(notice.id)}>
          <Icons.x />
        </button>
      </div>
      <CountdownBar key={`${notice.id}-${notice.countdownSeq}`} noticeId={notice.id} durationMs={notice.durationMs} />
    </div>
  );
}

function bannerShows(notice: IdentityNotice, personKeys?: ReadonlySet<string>, surface?: IdentityNoticeSurface): boolean {
  if (notice.origin !== "inline") return false; // card notices live in the merge card's own slot
  if (surface === "settings") return notice.surface === "settings";
  if (personKeys) return notice.surface !== "settings" && identityNoticeMatchesPerson(notice, personKeys);
  return surface === undefined || notice.surface !== "settings";
}

/** Inline status line for the latest merge / unmerge, with Undo. Scoped to one
 *  person by `personKeys`, or to Settings by `surface`. */
export function IdentityNoticeBanner({
  className,
  personKeys,
  surface,
}: {
  className?: string;
  personKeys?: ReadonlySet<string>;
  surface?: IdentityNoticeSurface;
}) {
  const notice = useIdentityNotice();
  if (!notice || !bannerShows(notice, personKeys, surface)) return null;
  return (
    <div className={"pm-notice" + (className ? ` ${className}` : "")} data-phase={notice.phase}>
      <IdentityNoticeRow notice={notice} />
    </div>
  );
}
