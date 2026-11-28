import { useCallback, useEffect, useState, type ReactNode } from "react";
import { Tooltip } from "@base-ui/react/tooltip";
import { call, onPush, type DictationModel, type MeetingModel, type ModelsSnapshot, type SpeakerModel } from "../bridge";
import { Icons } from "../components/Icons";

// Settings › Dictation (speech model) and Settings › Meetings (transcription
// and speaker models). Every model here runs on this Mac, free and offline.

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

type ModelMethod =
  | "models.selectDictation"
  | "models.downloadDictation"
  | "models.deleteDictation"
  | "models.selectMeeting"
  | "models.downloadMeeting"
  | "models.downloadSpeaker";

/** models.list, kept live by models.changed pushes. */
function useModels() {
  const [models, setModels] = useState<ModelsSnapshot | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [pending, setPending] = useState<string | null>(null);

  const load = useCallback(() => {
    call("models.list")
      .then((m) => { setModels(m); setError(null); })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    load();
    return onPush((e) => {
      if (e.name === "models.changed" && e.payload) setModels(e.payload);
    });
  }, [load]);

  const run = useCallback(async (method: ModelMethod, id: string) => {
    setPending(`${method}:${id}`);
    setError(null);
    try {
      setModels(await call(method, { id }));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setPending(null);
    }
  }, []);

  return { models, error, pending, run, reload: load };
}

/** "Nemotron Unified (Beta)" → name + a quiet Beta tag. */
function splitName(displayName: string): { name: string; beta: boolean } {
  const beta = /\(beta\)\s*$/i.test(displayName);
  return { name: displayName.replace(/\s*\(beta\)\s*$/i, ""), beta };
}

/** Drops the size from "… · ~500 MB": the size has its own column. */
function cleanDescription(description: string): string {
  return description
    .split(" · ")
    .filter((part) => !/^~?\s?\d[\d.,]*\s?(MB|GB)$/i.test(part.trim()))
    .join(" · ");
}

const pct = (p: number) => `${Math.round(Math.max(0, Math.min(1, p)) * 100)}%`;

function InUse() {
  return <span className="set-badge on"><span className="set-dot" aria-hidden="true" />In use</span>;
}

function Ready() {
  return <span className="mdl-ready"><Icons.check />Ready</span>;
}

function RemoveButton({ label, disabled, onClick }: { label: string; disabled?: boolean; onClick: () => void }) {
  return (
    <Tooltip.Root>
      <Tooltip.Trigger
        render={
          <button type="button" className="mdl-rm" aria-label={label} disabled={disabled} onClick={onClick}>
            <Icons.trash />
          </button>
        }
      />
      <Tooltip.Portal>
        <Tooltip.Positioner side="top" sideOffset={6}>
          <Tooltip.Popup className="tip">{label}</Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}

/** One model on the list's grid: name and description on the left, size and
 *  the one action on the right; progress or an error runs underneath. */
function ModelRow({
  name,
  tags,
  description,
  note,
  size,
  action,
  remove,
  progress,
  error,
  active,
  unavailable,
}: {
  name: string;
  tags?: string[];
  description: string;
  note?: ReactNode;
  size: string;
  action: ReactNode;
  remove?: ReactNode;
  progress?: { value: number; text?: string | null } | null;
  /** Shown under the row; the row's own action (then "Try again") retries. */
  error?: string | null;
  active?: boolean;
  unavailable?: boolean;
}) {
  return (
    <li className={"mdl" + (active ? " active" : "") + (unavailable ? " off" : "")} aria-current={active ? "true" : undefined}>
      <div className="mdl-w">
        <b className="mdl-name">
          {name}
          {tags?.map((t) => <span className="mdl-tag" key={t}>{t}</span>)}
        </b>
        <small className="mdl-desc">{description}</small>
        {note && <small className="mdl-note">{note}</small>}
      </div>
      <span className="mdl-size">{size}</span>
      <span className="mdl-act">{action}</span>
      <span className="mdl-rm-cell">{remove}</span>
      {progress && (
        <div className="mdl-prog" role="progressbar" aria-label={`${name} download`} aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round(progress.value * 100)}>
          <span className="mdl-bar"><span style={{ width: pct(progress.value) }} /></span>
          <small className="mdl-status">{progress.text || "Downloading…"}</small>
        </div>
      )}
      {error && !progress && (
        <small className="mdl-err" role="alert">{error}</small>
      )}
    </li>
  );
}

function CardError({ text, onRetry }: { text: string; onRetry: () => void }) {
  return (
    <div className="scr-err mdl-card-err" role="alert">
      <span>{text}</span>
      <button className="btn g sm" type="button" onClick={onRetry}>Retry</button>
    </div>
  );
}

function ListSkeleton({ rows }: { rows: number }) {
  return (
    <ul className="mdl-list" aria-busy="true">
      {Array.from({ length: rows }, (_, i) => (
        <li className="mdl skel" key={i}><span className="mdl-skel-line" /><span className="mdl-skel-line short" /></li>
      ))}
    </ul>
  );
}

// ── Settings › Dictation ────────────────────────────────────────────────

export function DictationModelsCard() {
  const { models, error, pending, run, reload } = useModels();
  const busy = models?.isDictationBusy ?? false;

  const actionFor = (m: DictationModel) => {
    if (m.isDownloading) return <span className="mdl-pct">{pct(m.downloadProgress)}</span>;
    const working = pending === `models.downloadDictation:${m.id}` || pending === `models.selectDictation:${m.id}`;
    if (m.isActive && m.error && !m.isLoaded) {
      return (
        <button type="button" className="btn p sm" disabled={busy || working} onClick={() => run("models.downloadDictation", m.id)}>
          Try again
        </button>
      );
    }
    if (m.isActive && m.isDownloaded) return <InUse />;
    if (m.isDownloaded) {
      return (
        <button type="button" className="btn s sm" disabled={busy || working} onClick={() => run("models.selectDictation", m.id)}>
          Use
        </button>
      );
    }
    return (
      <button type="button" className={"btn sm " + (m.isActive ? "p" : "s")} disabled={busy || working} onClick={() => run("models.downloadDictation", m.id)}>
        {m.error ? "Try again" : "Download"}
      </button>
    );
  };

  return (
    <div className="set-card">
      <span className="eyebrow">Speech model</span>
      <p className="set-card-desc">Runs on this Mac, offline. Download as many as you like and switch any time.</p>
      {error && <CardError text={error} onRetry={reload} />}
      {!models ? (
        <ListSkeleton rows={4} />
      ) : (
        <ul className="mdl-list with-rm">
          {models.dictation.map((m) => {
            const { name, beta } = splitName(m.displayName);
            return (
              <ModelRow
                key={m.id}
                name={name}
                tags={beta ? ["Beta"] : undefined}
                description={cleanDescription(m.description)}
                size={m.sizeLabel}
                active={m.isActive}
                action={actionFor(m)}
                remove={
                  m.isDownloaded && !m.isDownloading && m.sizeBytes > 0 ? (
                    <RemoveButton
                      label={`Remove ${name} download`}
                      disabled={busy || pending !== null}
                      onClick={() => run("models.deleteDictation", m.id)}
                    />
                  ) : null
                }
                progress={m.isDownloading ? { value: m.downloadProgress, text: m.statusText } : null}
                error={m.error}
              />
            );
          })}
        </ul>
      )}
    </div>
  );
}

// ── Settings › Meetings ─────────────────────────────────────────────────

export function MeetingModelsCards() {
  const { models, error, pending, run, reload } = useModels();
  const locked = Boolean(models?.isMeetingRecording);
  const meetingBusy = Boolean(models?.isMeetingDownloading);

  const meetingAction = (m: MeetingModel) => {
    if (m.isDownloading) return <span className="mdl-pct">{pct(m.downloadProgress)}</span>;
    if (m.unavailableReason) return <span className="mdl-na">Unavailable</span>;
    if (m.isActive && m.isDownloaded && !m.error) return <InUse />;
    if (m.isDownloaded) {
      return (
        <button
          type="button"
          className="btn s sm"
          disabled={locked || meetingBusy || pending !== null}
          onClick={() => run("models.selectMeeting", m.id)}
        >
          Use
        </button>
      );
    }
    return (
      <button
        type="button"
        className={"btn sm " + (m.isActive ? "p" : "s")}
        disabled={meetingBusy || pending !== null}
        onClick={() => run("models.downloadMeeting", m.id)}
      >
        {m.error ? "Try again" : "Download"}
      </button>
    );
  };

  const speakerAction = (m: SpeakerModel) => {
    if (m.isDownloading) return <span className="mdl-pct">{pct(m.downloadProgress)}</span>;
    if (m.isDownloaded) return <Ready />;
    return (
      <button type="button" className="btn s sm" disabled={pending !== null} onClick={() => run("models.downloadSpeaker", m.id)}>
        {m.error ? "Try again" : "Download"}
      </button>
    );
  };

  return (
    <>
      <div className="set-card">
        <span className="eyebrow">Transcription model</span>
        <p className="set-card-desc">
          {locked
            ? "Stop the current recording to switch models."
            : "Writes live captions and the final transcript. Runs on this Mac, offline."}
        </p>
        {error && <CardError text={error} onRetry={reload} />}
        {!models ? (
          <ListSkeleton rows={3} />
        ) : (
          <ul className="mdl-list">
            {models.meeting.map((m) => (
              <ModelRow
                key={m.id}
                name={m.displayName}
                tags={[...(m.isDefault ? ["Default"] : []), ...(m.sharesMemory ? ["Shared"] : [])]}
                description={m.unavailableReason ?? m.description}
                note={m.isActive && m.note ? m.note : null}
                size={m.sizeLabel}
                active={m.isActive}
                unavailable={Boolean(m.unavailableReason)}
                action={meetingAction(m)}
                progress={m.isDownloading ? { value: m.downloadProgress, text: "Downloading…" } : null}
                error={m.error}
              />
            ))}
          </ul>
        )}
      </div>

      <div className="set-card">
        <span className="eyebrow">Speaker models</span>
        <p className="set-card-desc">Tell voices apart so notes say who said what.</p>
        {!models ? (
          <ListSkeleton rows={2} />
        ) : (
          <ul className="mdl-list">
            {models.speakers.map((m) => (
              <ModelRow
                key={m.id}
                name={m.displayName}
                description={m.description}
                size={m.sizeLabel}
                action={speakerAction(m)}
                progress={m.isDownloading ? { value: m.downloadProgress, text: "Downloading…" } : null}
                error={m.error}
              />
            ))}
          </ul>
        )}
      </div>
    </>
  );
}
