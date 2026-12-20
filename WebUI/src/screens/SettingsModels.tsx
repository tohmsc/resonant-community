import { useCallback, useEffect, useId, useRef, useState, type ReactNode } from "react";
import { call, onPush, type DictationModel, type MeetingModel, type ModelsSnapshot } from "../bridge";
import { createBridgeCache } from "../bridgeCache";
import { Icons } from "../components/Icons";
import { MakerLogo } from "../components/MakerLogo";
import { effectiveTargetLanguages, languageCoverage, languageLabel, normalizeLanguage, recommendMeetingModel } from "../modelRecommend";
import { thisDevice } from "../platform";
import "./speech-models.css";
import { SettingsSection } from "../components/SettingsLayout";
import { LanguageChips, useLanguagesDisclosure } from "../components/LanguageChips";

// Settings › Speech Models (every dictation and meeting model) and the focused
// transcription card on Settings › Meetings. Every model runs on this Mac,
// free and offline. Speaker separation is handled for you (ensureSpeakerModels).

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

export type ModelMethod =
  | "models.selectDictation"
  | "models.downloadDictation"
  | "models.deleteDictation"
  | "models.selectMeeting"
  | "models.downloadMeeting"
  | "models.downloadSpeaker";

const MODELS_CACHE_TTL_MS = 2_000;
const modelsCache = createBridgeCache<ModelsSnapshot>(MODELS_CACHE_TTL_MS);

function fetchModelsCached(force = false): Promise<ModelsSnapshot> {
  return modelsCache.fetch(force, () => call("models.list"));
}

/** models.list, kept live by models.changed pushes. */
export function useModels() {
  const [models, setModels] = useState<ModelsSnapshot | null>(() => modelsCache.peek());
  const [error, setError] = useState<string | null>(null);
  const [pending, setPending] = useState<string | null>(null);

  const load = useCallback((force = true) => {
    fetchModelsCached(force)
      .then((m) => { setModels(m); setError(null); })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    load(false);
    return onPush((e) => {
      if (e.name === "models.changed" && e.payload) {
        modelsCache.prime(e.payload);
        setModels(e.payload);
      }
    });
  }, [load]);

  /** Runs one model command; resolves false when Swift rejects it. */
  const run = useCallback(async (method: ModelMethod, id: string): Promise<boolean> => {
    setPending(`${method}:${id}`);
    setError(null);
    try {
      const next = await call(method, { id });
      modelsCache.prime(next);
      setModels(next);
      return true;
    } catch (e) {
      setError(errorText(e));
      return false;
    } finally {
      setPending(null);
    }
  }, []);

  return { models, error, pending, run, reload: () => load(true) };
}

export type ModelsApi = ReturnType<typeof useModels>;

/** Voice ID and speaker labels need the speaker models; fetch them quietly. */
export async function ensureSpeakerModels(): Promise<void> {
  try {
    await call("models.ensureSpeakers");
  } catch {
    // Best effort: enrollment shows its own state if models are still missing.
  }
}

/** "Nemotron Unified (Beta)" → name + a quiet Beta tag. */
export function splitName(displayName: string): { name: string; beta: boolean } {
  const beta = /\(beta\)\s*$/i.test(displayName);
  return { name: displayName.replace(/\s*\(beta\)\s*$/i, ""), beta };
}

/** Drops the size from "… · ~500 MB": the size has its own column. */
export function cleanDescription(description: string): string {
  return description
    .split(" · ")
    .filter((part) => !/^~?\s?\d[\d.,]*\s?(MB|GB)$/i.test(part.trim()))
    .join(" · ");
}

export { MakerLogo };

export const pct = (p: number) => `${Math.round(Math.max(0, Math.min(1, p)) * 100)}%`;


export function InUse() {
  return <span className="set-badge on"><span className="set-dot" aria-hidden="true" />In use</span>;
}

export function RemoveButton({ label, disabled, onClick }: { label: string; disabled?: boolean; onClick: () => void }) {
  return (
    <button type="button" className="mdl-rm" aria-label={label} data-tip={label} disabled={disabled} onClick={onClick}>
      <Icons.trash />
    </button>
  );
}

/** "25 languages": plain text, or a quiet button that unfolds the language chips. */
function ModelCoverage({
  coverage,
  name,
  expandable,
  open,
  detailId,
  onToggle,
}: {
  coverage: string;
  name: string;
  expandable: boolean;
  open: boolean;
  detailId: string;
  onToggle: () => void;
}) {
  if (!expandable) return <span className="mdl-cov">{coverage}</span>;
  return (
    <button
      type="button"
      className="mdl-cov mdl-cov-btn"
      aria-label={`${coverage} for ${name}`}
      aria-expanded={open}
      aria-controls={open ? detailId : undefined}
      data-tip={`${open ? "Hide" : "Show"} the ${coverage} ${name} understands`}
      onClick={onToggle}
    >
      {coverage}
      <span className={"sm-chev" + (open ? " open" : "")} aria-hidden="true"><Icons.chev /></span>
    </button>
  );
}

/** One model on the list's grid: logo, name and description on the left, size
 *  and the one action on the right; progress or an error runs underneath. */
export function ModelRow({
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
  logo,
  recommended,
  coverage,
  supportedLanguages,
  targets,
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
  logo?: ReactNode;
  recommended?: boolean;
  /** "English only", "25 languages". */
  coverage?: string;
  /** With more than one, the coverage unfolds into the language chips. */
  supportedLanguages?: readonly string[];
  /** Languages you dictate in: they lead the chips, filled. */
  targets?: readonly string[];
}) {
  const langs = useLanguagesDisclosure(coverage ? supportedLanguages : null, useId());
  return (
    <li className={"mdl" + (active ? " active" : "") + (unavailable ? " off" : "") + (logo ? " has-logo" : "") + (recommended ? " rec" : "")} aria-current={active ? "true" : undefined}>
      {logo}
      <div className="mdl-w">
        <b className="mdl-name">
          {name}
          {recommended && <span className={"mdl-tag rec best" + (active ? " is-active" : "")}>Best fit</span>}
          {tags?.map((t) => <span className={t === "Beta" ? "mdl-tag beta" : "mdl-tag"} key={t}>{t}</span>)}
        </b>
        <small className="mdl-desc">
          {coverage && (
            <ModelCoverage
              coverage={coverage}
              name={name}
              expandable={langs.expandable}
              open={langs.open}
              detailId={langs.detailId}
              onToggle={langs.toggle}
            />
          )}
          {coverage && description && <span aria-hidden="true"> · </span>}
          {description}
        </small>
        {note && <small className="mdl-note">{note}</small>}
      </div>
      <span className="mdl-size">{size}</span>
      <span className="mdl-act">{action}</span>
      <span className="mdl-rm-cell">{remove}</span>
      {langs.open && <LanguageChips codes={supportedLanguages ?? []} targets={targets} className="mdl-langs" id={langs.detailId} />}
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

export function CardError({ text, onRetry }: { text: string; onRetry: () => void }) {
  return (
    <div className="scr-err mdl-card-err" role="alert">
      <span>{text}</span>
      <button className="btn g sm" type="button" onClick={onRetry}>Retry</button>
    </div>
  );
}

export function ListSkeleton({ rows }: { rows: number }) {
  return (
    <ul className="mdl-list" aria-busy="true">
      {Array.from({ length: rows }, (_, i) => (
        <li className="mdl skel" key={i}><span className="mdl-skel-line" /><span className="mdl-skel-line short" /></li>
      ))}
    </ul>
  );
}

// ── actions shared by the cards and the Speech Models screen ────────────

/** The one action for a dictation model row. */
export function dictationAction(m: DictationModel, api: ModelsApi): ReactNode {
  const { models, pending, run } = api;
  const busy = models?.isDictationBusy ?? false;
  if (m.isDownloading) return <span className="mdl-pct">{m.isDownloaded ? "Loading…" : pct(m.downloadProgress)}</span>;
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
}

/** Downloads a meeting model and, once it lands, switches to it (Swift's
 *  download doesn't select). Returns the id waiting to be selected. */
export function useMeetingSwitch(api: ModelsApi) {
  const { models, run } = api;
  const [waitingFor, setWaitingFor] = useState<string | null>(null);
  const ran = useRef<string | null>(null);

  useEffect(() => {
    if (!waitingFor || !models) return;
    const m = models.meeting.find((x) => x.id === waitingFor);
    if (!m || m.error) { setWaitingFor(null); return; }
    if (m.isActive) { setWaitingFor(null); return; }
    if (m.isDownloaded && !m.isDownloading && !models.isMeetingDownloading && ran.current !== waitingFor) {
      ran.current = waitingFor;
      void run("models.selectMeeting", waitingFor).finally(() => setWaitingFor(null));
    }
  }, [models, waitingFor, run]);

  const switchTo = useCallback((m: MeetingModel) => {
    if (m.isDownloaded) { void run("models.selectMeeting", m.id); return; }
    ran.current = null;
    setWaitingFor(m.id);
    // A rejected download never reaches the model's own error, so stop waiting here.
    void run("models.downloadMeeting", m.id).then((ok) => { if (!ok) setWaitingFor(null); });
  }, [run]);

  return { switchTo, waitingFor };
}

/** The one action for a meeting model row. */
export function meetingAction(m: MeetingModel, api: ModelsApi): ReactNode {
  const { models, pending, run } = api;
  const locked = Boolean(models?.isMeetingRecording);
  const meetingBusy = Boolean(models?.isMeetingDownloading);
  if (m.isDownloading) return <span className="mdl-pct">{pct(m.downloadProgress)}</span>;
  if (m.unavailableReason) return <span className="mdl-na">Unavailable</span>;
  if (m.isActive && m.isDownloaded && !m.error) return <InUse />;
  if (m.isDownloaded) {
    return (
      <button type="button" className="btn s sm" disabled={locked || meetingBusy || pending !== null} onClick={() => run("models.selectMeeting", m.id)}>
        Use
      </button>
    );
  }
  return (
    <button type="button" className={"btn sm " + (m.isActive ? "p" : "s")} disabled={meetingBusy || pending !== null} onClick={() => run("models.downloadMeeting", m.id)}>
      {m.error ? "Try again" : "Download"}
    </button>
  );
}

/** A dictation model row with logo, coverage and remove button. */
export function DictationModelRow({ m, api, recommended, targets }: { m: DictationModel; api: ModelsApi; recommended?: boolean; targets?: readonly string[] }) {
  const { name, beta } = splitName(m.displayName);
  const busy = api.models?.isDictationBusy ?? false;
  return (
    <ModelRow
      name={name}
      logo={<MakerLogo model={m} />}
      recommended={recommended}
      coverage={languageCoverage(m)}
      supportedLanguages={m.supportedLanguages}
      targets={targets}
      tags={beta ? ["Beta"] : undefined}
      description={cleanDescription(m.description)}
      size={m.sizeLabel}
      active={m.isActive}
      action={dictationAction(m, api)}
      remove={
        m.isDownloaded && !m.isDownloading && m.sizeBytes > 0 ? (
          <RemoveButton
            label={`Remove ${name} download`}
            disabled={busy || api.pending !== null}
            onClick={() => api.run("models.deleteDictation", m.id)}
          />
        ) : null
      }
      progress={m.isDownloading ? { value: m.downloadProgress, text: m.statusText } : null}
      error={m.error}
    />
  );
}

/** A meeting transcription model row with logo and coverage. */
export function MeetingModelRow({ m, api, recommended, targets }: { m: MeetingModel; api: ModelsApi; recommended?: boolean; targets?: readonly string[] }) {
  const { name, beta } = splitName(m.displayName);
  const tags = [
    ...(beta ? ["Beta"] : []),
    ...(m.isDefault ? ["Default"] : []),
    ...(m.sharesMemory ? ["Shared"] : []),
  ];
  return (
    <ModelRow
      name={name}
      logo={<MakerLogo model={m} />}
      recommended={recommended}
      coverage={languageCoverage(m)}
      supportedLanguages={m.supportedLanguages}
      targets={targets}
      tags={tags}
      description={m.unavailableReason ?? m.description}
      note={m.isActive && m.note ? m.note : null}
      size={m.sizeLabel}
      active={m.isActive}
      unavailable={Boolean(m.unavailableReason)}
      action={meetingAction(m, api)}
      progress={m.isDownloading ? { value: m.downloadProgress, text: "Downloading…" } : null}
      error={m.error}
    />
  );
}

// ── Settings › Dictation (kept for any caller; Speech Models is the full view) ──

export function DictationModelsCard() {
  const api = useModels();
  const { models, error, reload } = api;
  return (
    <SettingsSection title="Speech model" description={<>Runs on {thisDevice()}, offline. Download as many as you like and switch any time.</>}>
      {error && <CardError text={error} onRetry={reload} />}
      {!models ? (
        <ListSkeleton rows={4} />
      ) : (
        <ul className="mdl-list with-rm with-logo">
          {models.dictation.map((m) => <DictationModelRow key={m.id} m={m} api={api} />)}
        </ul>
      )}
    </SettingsSection>
  );
}

// ── Settings › Meetings ─────────────────────────────────────────────────

/** Settings › Meetings: the model in use, a one-click suggestion for your
 *  language, and every other model behind a disclosure. */
export function MeetingModelsCards({ language, primedLanguages, onOpenSpeechModels }: { language?: string; primedLanguages?: string[]; onOpenSpeechModels?: () => void }) {
  const api = useModels();
  const { models, error, reload, pending } = api;
  const { switchTo, waitingFor } = useMeetingSwitch(api);
  const [showAll, setShowAll] = useState(false);
  const [checked, setChecked] = useState(false);
  const locked = Boolean(models?.isMeetingRecording);
  const lang = normalizeLanguage(language);
  const targets = effectiveTargetLanguages(lang, primedLanguages);
  const label = targets.length > 1 ? targets.map((c) => languageLabel(c)).join(" and ") : languageLabel(lang);

  const rec = models ? recommendMeetingModel(models.meeting, lang, primedLanguages) : null;
  const active = models?.meeting.find((m) => m.isActive) ?? null;
  const recIsActive = Boolean(rec && rec.model.isActive && rec.model.isDownloaded);
  const recBusy = Boolean(rec && (rec.model.isDownloading || waitingFor === rec.model.id));
  const others = models?.meeting.filter((m) => m.id !== active?.id) ?? [];

  return (
    <SettingsSection title="Transcription model" description={<>{locked ? "Stop the current recording to switch models." : `Writes live captions and the final transcript. Runs on ${thisDevice()}, offline.`}</>} action={<>{onOpenSpeechModels && (
          <button type="button" className="btn g sm sm-link" onClick={onOpenSpeechModels}>
            Manage in Speech Models<Icons.chev />
          </button>
        )}</>}>
      {error && <CardError text={error} onRetry={reload} />}

      {!models ? (
        <ListSkeleton rows={1} />
      ) : (
        <>
          {active && (
            <ul className="mdl-list with-logo">
              <MeetingModelRow m={active} api={api} recommended={checked && recIsActive} targets={targets} />
            </ul>
          )}

          <div className={"sm-suggest" + (checked ? " open" : "")} role="status" aria-live="polite">
            <span className="sm-suggest-ic" aria-hidden="true">{checked && recIsActive ? <Icons.check /> : <Icons.speech />}</span>
            <div className="sm-suggest-w">
              {!checked ? (
                <>
                  <b>Best model for {label}</b>
                  <small>Check which local model fits the language you speak.</small>
                </>
              ) : !rec ? (
                <>
                  <b>No local model covers {label} yet</b>
                  <small>Set the language to Auto-detect in Dictation, or keep the current model.</small>
                </>
              ) : recIsActive ? (
                <>
                  <b>You’re on the best fit for {label}</b>
                  <small>{rec.model.displayName}. {rec.reason}</small>
                </>
              ) : (
                <>
                  <b><MakerLogo model={rec.model} size={14} />{rec.model.displayName} for {label}</b>
                  <small>{rec.reason}</small>
                </>
              )}
            </div>
            {!checked ? (
              <button type="button" className="btn s sm" onClick={() => setChecked(true)}>Suggest</button>
            ) : rec && !recIsActive ? (
              recBusy ? (
                <span className="mdl-pct">{rec.model.isDownloading ? pct(rec.model.downloadProgress) : "Switching…"}</span>
              ) : (
                <button
                  type="button"
                  className="btn p sm"
                  disabled={locked || Boolean(rec.model.unavailableReason) || pending !== null || Boolean(models.isMeetingDownloading)}
                  onClick={() => switchTo(rec.model)}
                >
                  {rec.model.isDownloaded ? "Use" : "Download & use"}
                </button>
              )
            ) : null}
          </div>

          {others.length > 0 && (
            <div className="sm-more">
              <button type="button" className="sm-disclose" aria-expanded={showAll} onClick={() => setShowAll((o) => !o)}>
                <span className={"sm-chev" + (showAll ? " open" : "")} aria-hidden="true"><Icons.chev /></span>
                {showAll ? "Hide other models" : `All models (${others.length})`}
              </button>
              {showAll && (
                <ul className="mdl-list with-logo">
                  {others.map((m) => (
                    <MeetingModelRow key={m.id} m={m} api={api} recommended={checked && rec?.model.id === m.id} targets={targets} />
                  ))}
                </ul>
              )}
            </div>
          )}
        </>
      )}
    </SettingsSection>
  );
}
