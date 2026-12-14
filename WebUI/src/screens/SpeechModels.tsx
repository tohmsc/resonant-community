import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { call, type DictationModel, type FullSettings, type MeetingModel, type ModelsSnapshot } from "../bridge";
import { Icons } from "../components/Icons";
import { byNewest, combinedDownloadMB, formatReleased, releasedOn } from "../modelCatalog";
import {
  dictationModelLanguageWarning,
  effectiveTargetLanguages,
  languageCoverage,
  languageLabel,
  modelSupportsAllLanguages,
  modelSupportsLanguage,
  normalizeLanguage,
  normalizePrimedLanguages,
  recommendDictationModel,
  recommendMeetingModel,
} from "../modelRecommend";
import { SettingsHead } from "./Settings";
import {
  CardError,
  ListSkeleton,
  MakerLogo,
  RemoveButton,
  cleanDescription,
  dictationAction,
  meetingAction,
  pct,
  splitName,
  useMeetingSwitch,
  useModels,
  type ModelsApi,
} from "./SettingsModels";
import "../screens.css";
import "./speech-models.css";
import { thisDevice } from "../platform";
import { SettingsNavRow, SettingsSection } from "../components/SettingsLayout";
import { LanguageChips, sortLanguagesForDisplay, useLanguagesDisclosure } from "../components/LanguageChips";

// Settings › Speech Models.
//  1. Your setup: the language you speak, the one recommended setup for it,
//     and which model does each job (dictation, meetings) with a switcher.
//  2. Dictation models and Meeting models: every model, newest first, on one
//     column grid (model · languages · released · size · action). Models that
//     don't officially support your language fold away under the list.

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

/** "German", "English and German": the languages a model has to cover. */
const targetsLabel = (targets: string[]) =>
  targets.length <= 1 ? languageLabel(targets[0] ?? "auto") : `${targets.slice(0, -1).map(languageLabel).join(", ")} and ${languageLabel(targets.at(-1))}`;

/** Does `m` cover every language you dictate in (always true for Auto-detect alone)? */
const coversTargets = (m: AnyModel, targets: string[]) => targets.length === 0 || modelSupportsAllLanguages(m, targets);

type AnyModel = DictationModel | MeetingModel;

const modelName = (m: AnyModel) => splitName(m.displayName).name;
const isBetaName = (m: AnyModel) => splitName(m.displayName).beta;
const unavailable = (m: AnyModel) => ("unavailableReason" in m ? m.unavailableReason ?? null : null);

function formatMB(mb: number): string {
  return mb >= 1000 ? `${(mb / 1000).toFixed(1).replace(/\.0$/, "")} GB` : `${Math.round(mb)} MB`;
}

/** A model's languages as labels: the ones you dictate in first (in `targets` order), then A–Z. */
export function languageNames(m: AnyModel, targets: readonly string[]): string[] {
  return sortLanguagesForDisplay(m.supportedLanguages ?? [], targets).map((c) => languageLabel(c));
}

/** The "25 languages ›" disclosure for a model's language chips (none for one language). */
const useLanguageDisclosure = (m: AnyModel | null, idPrefix: string) =>
  useLanguagesDisclosure(m?.supportedLanguages, `${idPrefix}-${m?.id ?? "none"}`);

function LanguagesButton({
  m,
  open,
  detailId,
  text,
  onToggle,
}: {
  m: AnyModel;
  open: boolean;
  detailId: string;
  /** The face; defaults to the coverage ("25 languages"). */
  text?: string;
  onToggle: () => void;
}) {
  const summary = languageSummary(m);
  return (
    <button
      type="button"
      className="cat-langs-btn"
      aria-label={`${summary} for ${modelName(m)}`}
      data-tip={text ? `${open ? "Hide" : "Show"} the ${summary} ${modelName(m)} understands` : undefined}
      aria-expanded={open}
      aria-controls={open ? detailId : undefined}
      onClick={onToggle}
    >
      {text ?? summary}
      <span className={"sm-chev" + (open ? " open" : "")} aria-hidden="true"><Icons.chev /></span>
    </button>
  );
}

/** "English", "18 languages", or "—" when the app doesn't know. */
function languageSummary(m: AnyModel): string {
  const langs = m.supportedLanguages ?? [];
  if (langs.length === 1) return languageLabel(langs[0]);
  return languageCoverage(m) || "—";
}

// ── 1. Your setup ─────────────────────────────────────────────────────────

/** A "Switch" button over a native model menu. Models for other languages are
 *  grouped last so the menu reads as "what fits you" first. */
function Switcher({
  label,
  value,
  models,
  recId,
  targets,
  disabled,
  onPick,
}: {
  label: string;
  value: string;
  models: AnyModel[];
  recId?: string;
  /** Languages the model should cover; empty for Auto-detect. */
  targets: string[];
  disabled?: boolean;
  onPick: (id: string) => void;
}) {
  const text = (m: AnyModel) => {
    const parts = [modelName(m)];
    if (m.id === recId) parts.push("best fit");
    if (unavailable(m)) parts.push(`unavailable on ${thisDevice()}`);
    else if (!m.isDownloaded) parts.push(`${m.sizeLabel.replace(/^~\s?/, "")} download`);
    return parts.join(" · ");
  };
  const sorted = byNewest(models);
  const fits = sorted.filter((m) => coversTargets(m, targets));
  const rest = sorted.filter((m) => !coversTargets(m, targets));
  const option = (m: AnyModel) => <option key={m.id} value={m.id} disabled={Boolean(unavailable(m))}>{text(m)}</option>;

  return (
    <span className={"sm-switch btn s sm" + (disabled ? " off" : "")}>
      Switch<Icons.chevDown />
      <select
        aria-label={label}
        value={value}
        disabled={disabled}
        onChange={(e) => { if (e.target.value && e.target.value !== value) onPick(e.target.value); }}
      >
        {!value && <option value="">Choose a model</option>}
        {rest.length > 0 ? (
          <>
            <optgroup label={`Supports ${targetsLabel(targets)}`}>{fits.map(option)}</optgroup>
            <optgroup label="Other languages">{rest.map(option)}</optgroup>
          </>
        ) : (
          fits.map(option)
        )}
      </select>
    </span>
  );
}

/** A slot's meta line ("25 languages · ~500 MB · Ready"), then a quiet "Languages ›"
 *  that unfolds every language the model understands, yours first. */
function SlotMeta({ kind, model, meta, targets }: { kind: string; model: AnyModel | null; meta: string; targets: readonly string[] }) {
  const langs = useLanguageDisclosure(model, `sm-slot-langs-${kind.toLowerCase()}`);
  const expandable = model !== null && langs.expandable;
  return (
    <>
      <span className="sm-slot-meta">
        <small>{meta}</small>
        {expandable && <LanguagesButton m={model} open={langs.open} detailId={langs.detailId} text="Languages" onToggle={langs.toggle} />}
      </span>
      {expandable && langs.open && (
        <LanguageChips codes={model.supportedLanguages ?? []} targets={targets} className="sm-slot-langs" id={langs.detailId} />
      )}
    </>
  );
}

/** One job on the controller: which model does it, its state, and a switcher. */
export function SlotRow({
  kind,
  model,
  isBest,
  meta,
  progress,
  error,
  switcher,
  targets = [],
}: {
  kind: string;
  model: AnyModel | null;
  isBest: boolean;
  meta: string;
  progress: number | null;
  error?: string | null;
  switcher: ReactNode;
  /** Languages you dictate in: they lead the chip strip, filled. */
  targets?: readonly string[];
}) {
  return (
    <div className="sm-slot">
      <span className="sm-slot-k eyebrow">{kind}</span>
      {model ? <MakerLogo model={model} /> : <span className="mdl-logo" aria-hidden="true" />}
      <div className="sm-slot-w">
        <b>
          {model ? modelName(model) : "No model chosen"}
          {isBest && <span className="mdl-tag best is-active">Best fit</span>}
          {model && isBetaName(model) && <span className="mdl-tag beta">Beta</span>}
        </b>
        <SlotMeta kind={kind} model={model} meta={meta} targets={targets} />
        {progress !== null && (
          <span className="mdl-bar" role="progressbar" aria-label={`${kind} model download`} aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round(progress * 100)}>
            <span style={{ width: pct(progress) }} />
          </span>
        )}
        {error && <small className="sm-slot-err" role="alert">{error}</small>}
      </div>
      {switcher}
    </div>
  );
}

// ── 2. The catalog ────────────────────────────────────────────────────────

function CatalogHead() {
  return (
    <div className="cat-head set-flush" aria-hidden="true">
      <span />
      <span>Model</span>
      <span>Languages</span>
      <span>Released</span>
      <span className="r">Size</span>
      <span />
      <span />
    </div>
  );
}

export function CatalogRow({
  m,
  lang,
  primedLanguages,
  best,
  action,
  remove,
  progress,
  error,
}: {
  m: AnyModel;
  lang: string;
  /** Primed languages; a model missing one of them is tagged too. */
  primedLanguages?: string[];
  best: boolean;
  action: ReactNode;
  remove?: ReactNode;
  progress: { value: number; text?: string | null } | null;
  error?: string | null;
}) {
  const langs = useLanguageDisclosure(m, "cat-langs");
  const name = modelName(m);
  const targets = effectiveTargetLanguages(lang, primedLanguages);
  const missing = targets.filter((c) => !modelSupportsLanguage(m, c));
  const off = unavailable(m);
  const released = formatReleased(releasedOn(m.id));
  const desc = off ?? cleanDescription(m.description);

  return (
    <li className={"cat-row" + (m.isActive ? " active" : "") + (off ? " off" : "")} aria-current={m.isActive ? "true" : undefined}>
      <MakerLogo model={m} />
      <div className="cat-w">
        <b className="mdl-name">
          {name}
          {best && <span className={"mdl-tag best" + (m.isActive ? " is-active" : "")}>Best fit</span>}
          {isBetaName(m) && <span className="mdl-tag beta">Beta</span>}
          {missing.length > 0 && <span className="mdl-tag mismatch">No {targetsLabel(missing)}</span>}
        </b>
        {desc && <small className="mdl-desc">{desc}</small>}
        <small className="cat-meta-narrow">{released} · {m.sizeLabel}</small>
      </div>
      <span className="cat-langs-cell">
        {langs.expandable ? (
          <LanguagesButton m={m} open={langs.open} detailId={langs.detailId} onToggle={langs.toggle} />
        ) : (
          <span className="cat-langs-one">{languageSummary(m)}</span>
        )}
      </span>
      <span className="cat-date">{released}</span>
      <span className="mdl-size">{m.sizeLabel}</span>
      <span className="mdl-act">{action}</span>
      <span className="mdl-rm-cell">{remove}</span>
      {langs.open && <LanguageChips codes={m.supportedLanguages ?? []} targets={targets} className="cat-langs" id={langs.detailId} />}
      {progress && (
        <div className="mdl-prog" role="progressbar" aria-label={`${name} download`} aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round(progress.value * 100)}>
          <span className="mdl-bar"><span style={{ width: pct(progress.value) }} /></span>
          <small className="mdl-status">{progress.text || "Downloading…"}</small>
        </div>
      )}
      {error && !progress && <small className="mdl-err" role="alert">{error}</small>}
    </li>
  );
}

/** One catalog card: newest first; models that don't cover `lang` fold away. */
function Catalog<M extends AnyModel>({
  title,
  desc,
  models,
  targets,
  recId,
  row,
}: {
  title: string;
  desc: string;
  models: M[] | null;
  /** Languages a model must cover to stay in the main list; empty for Auto-detect. */
  targets: string[];
  recId?: string;
  row: (m: M, best: boolean) => ReactNode;
}) {
  const [showOthers, setShowOthers] = useState(false);
  const sorted = models ? byNewest(models) : [];
  // The model in use always stays visible, even when it doesn't fit.
  const fits = sorted.filter((m) => m.isActive || coversTargets(m, targets));
  const others = sorted.filter((m) => !m.isActive && !coversTargets(m, targets));

  return (
    <SettingsSection title={title} description={<>{desc}</>}>
      {!models ? (
        <ListSkeleton rows={4} />
      ) : (
        <>
          <CatalogHead />
          <ul className={"cat-list" + (others.length > 0 ? "" : " set-flush")}>{fits.map((m) => row(m, m.id === recId))}</ul>
          {others.length > 0 && (
            <div className="sm-more set-flush">
              <button type="button" className="sm-disclose" aria-expanded={showOthers} onClick={() => setShowOthers((o) => !o)}>
                <span className={"sm-chev" + (showOthers ? " open" : "")} aria-hidden="true"><Icons.chev /></span>
                {showOthers
                  ? "Hide models for other languages"
                  : `${others.length} more ${others.length === 1 ? "model doesn’t" : "models don’t"} support ${targetsLabel(targets)}`}
              </button>
              {showOthers && <ul className="cat-list">{others.map((m) => row(m, false))}</ul>}
            </div>
          )}
        </>
      )}
    </SettingsSection>
  );
}

function dictationRow(m: DictationModel, best: boolean, lang: string, primed: string[], api: ModelsApi) {
  const busy = api.models?.isDictationBusy ?? false;
  return (
    <CatalogRow
      key={m.id}
      m={m}
      lang={lang}
      primedLanguages={primed}
      best={best}
      action={dictationAction(m, api)}
      remove={
        m.isDownloaded && !m.isDownloading && m.sizeBytes > 0 ? (
          <RemoveButton
            label={`Remove ${modelName(m)} download`}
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

function meetingRow(m: MeetingModel, best: boolean, lang: string, primed: string[], api: ModelsApi) {
  return (
    <CatalogRow
      key={m.id}
      m={m}
      lang={lang}
      primedLanguages={primed}
      best={best}
      action={meetingAction(m, api)}
      progress={m.isDownloading ? { value: m.downloadProgress, text: "Downloading…" } : null}
      error={m.error}
    />
  );
}

export type RecommendedSetupState = { dict: string | null; meet: string | null };

export type RecommendedSetupAction =
  | { kind: "wait" }
  | { kind: "clear" }
  | { kind: "advanceToMeeting" }
  | { kind: "markDictBusy" }
  | { kind: "markMeetBusy" }
  | { kind: "runMeeting"; method: "models.selectMeeting" | "models.downloadMeeting"; id: string; step: string };

function isDictationSetupCancelled(d: DictationModel, dictSawBusy: boolean): boolean {
  if (!d.isActive) return true;
  if (d.error && !d.isDownloading) return true;
  return dictSawBusy && !d.isDownloaded;
}

function resolveRecommendedDictationStep(
  dictId: string,
  models: ModelsSnapshot,
  dictSawBusy: boolean,
): RecommendedSetupAction {
  const d = models.dictation.find((x) => x.id === dictId);
  if (!d) return { kind: "clear" };
  if (d.isDownloading) return { kind: "markDictBusy" };
  if (isDictationSetupCancelled(d, dictSawBusy)) return { kind: "clear" };
  if (models.isDictationBusy) return { kind: "wait" };
  return d.isDownloaded ? { kind: "advanceToMeeting" } : { kind: "wait" };
}

function isMeetingSetupTerminal(m: MeetingModel, sent: string | null): boolean {
  if (m.unavailableReason) return true;
  if (m.isActive && m.isDownloaded) return true;
  return Boolean(m.error && sent && !m.isDownloading);
}

function nextMeetingCommand(
  m: MeetingModel,
): Extract<RecommendedSetupAction, { kind: "runMeeting" }> {
  return {
    kind: "runMeeting",
    method: m.isDownloaded ? "models.selectMeeting" : "models.downloadMeeting",
    id: m.id,
    step: `${m.isDownloaded ? "select" : "download"}:${m.id}`,
  };
}

function resolveSentOrNextMeetingStep(
  m: MeetingModel,
  meetSawBusy: boolean,
  sent: string | null,
): RecommendedSetupAction {
  const next = nextMeetingCommand(m);
  if (sent !== next.step) return next;
  if (next.step.startsWith("select:") || (meetSawBusy && !m.isDownloaded)) {
    return { kind: "clear" };
  }
  return { kind: "wait" };
}

function isAnyTransferBusy(models: ModelsSnapshot): boolean {
  return models.isMeetingDownloading || models.isDictationBusy;
}

function resolveRecommendedMeetingStep(
  meetId: string | null,
  models: ModelsSnapshot,
  meetSawBusy: boolean,
  sent: string | null,
): RecommendedSetupAction {
  const m = meetId ? models.meeting.find((x) => x.id === meetId) : null;
  if (!m || isMeetingSetupTerminal(m, sent)) return { kind: "clear" };
  if (m.isDownloading) return { kind: "markMeetBusy" };
  if (isAnyTransferBusy(models)) return { kind: "wait" };
  if (m.isDownloaded && models.isMeetingRecording) return { kind: "wait" };
  return resolveSentOrNextMeetingStep(m, meetSawBusy, sent);
}

/** Pure next-step resolver for the "Use recommended" setup controller so
 *  cancelled, failed, or externally switched installs never leave the button
 *  stuck in "Setting up…". */
export function resolveRecommendedSetupStep(
  setup: RecommendedSetupState,
  models: ModelsSnapshot,
  state: { dictSawBusy: boolean; meetSawBusy: boolean; sent: string | null },
): RecommendedSetupAction {
  if (setup.dict) {
    return resolveRecommendedDictationStep(setup.dict, models, state.dictSawBusy);
  }
  return resolveRecommendedMeetingStep(setup.meet, models, state.meetSawBusy, state.sent);
}

// ── the screen ────────────────────────────────────────────────────────────

export function SpeechModelsScreen({ onBack, onOpenLanguages }: {
  onBack?: () => void;
  /** Languages are set in Dictation; this page only says what they are. */
  onOpenLanguages?: () => void;
}) {
  const api = useModels();
  const { models, error, reload, pending, run } = api;
  const { switchTo, waitingFor } = useMeetingSwitch(api);
  const [s, setS] = useState<FullSettings | null>(null);
  const [settingsError, setSettingsError] = useState<string | null>(null);
  /** "Use recommended" in progress: the models it still has to put in place,
   *  dictation first, then meetings. */
  const [setup, setSetup] = useState<RecommendedSetupState | null>(null);
  /** The last meeting command the setup sent, so each is sent once. */
  const sent = useRef<string | null>(null);
  const dictSawBusy = useRef(false);
  const meetSawBusy = useRef(false);

  const loadSettings = useCallback(() => {
    call("settings.full")
      .then((next) => { setS(next); setSettingsError(null); })
      .catch((e) => setSettingsError(errorText(e)));
  }, []);

  useEffect(loadSettings, [loadSettings]);

  const lang = normalizeLanguage(s?.transcriptionLanguage);
  const primed = normalizePrimedLanguages(s?.primedLanguages);
  const targets = effectiveTargetLanguages(lang, primed);
  const label = targets.length > 1 ? targetsLabel(targets) : languageLabel(lang);
  const dictRec = models ? recommendDictationModel(models.dictation, lang, primed) : null;
  const meetRec = models ? recommendMeetingModel(models.meeting, lang, primed) : null;
  const dictBusy = models?.isDictationBusy ?? false;
  const meetingBusy = Boolean(models?.isMeetingDownloading);
  const locked = Boolean(models?.isMeetingRecording);

  const activeDict = models?.dictation.find((m) => m.isActive) ?? null;
  const activeMeet = models?.meeting.find((m) => m.isActive) ?? null;
  const dictIsBest = Boolean(dictRec && activeDict?.id === dictRec.model.id && activeDict.isDownloaded);
  const dictWarning = dictationModelLanguageWarning(activeDict, lang, dictRec, primed);
  const meetIsBest = Boolean(meetRec && activeMeet?.id === meetRec.model.id && activeMeet.isDownloaded);
  const needsDict = Boolean(dictRec && !dictIsBest);
  const needsMeet = Boolean(meetRec && !meetIsBest);

  // Drive "Use recommended" from the live snapshot, never from a command's
  // reply: Swift answers a download before it has started, so a reply can look
  // idle. Dictation must be active and on disk before meetings move, since both
  // can share one set of weights and Swift runs one download at a time.
  useEffect(() => {
    if (!setup || !models || pending !== null) return;
    const action = resolveRecommendedSetupStep(setup, models, {
      dictSawBusy: dictSawBusy.current,
      meetSawBusy: meetSawBusy.current,
      sent: sent.current,
    });
    switch (action.kind) {
      case "clear":
        setSetup(null);
        break;
      case "markDictBusy":
        dictSawBusy.current = true;
        break;
      case "advanceToMeeting":
        meetSawBusy.current = false;
        sent.current = null;
        setSetup({ ...setup, dict: null });
        break;
      case "markMeetBusy":
        meetSawBusy.current = true;
        break;
      case "runMeeting":
        meetSawBusy.current = false;
        sent.current = action.step;
        void run(action.method, action.id).then((ok) => {
          if (!ok) setSetup(null);
        });
        break;
      case "wait":
        break;
    }
  }, [setup, models, pending, run]);

  const pickDictation = useCallback((id: string) => {
    const m = models?.dictation.find((x) => x.id === id);
    if (m) void run(m.isDownloaded ? "models.selectDictation" : "models.downloadDictation", m.id);
  }, [models, run]);

  const pickMeeting = useCallback((id: string) => {
    const m = models?.meeting.find((x) => x.id === id);
    if (m) switchTo(m);
  }, [models, switchTo]);

  const applyRecommended = useCallback(() => {
    if (!dictRec && !meetRec) return;
    sent.current = null;
    dictSawBusy.current = false;
    meetSawBusy.current = false;
    setSetup({ dict: needsDict && dictRec ? dictRec.model.id : null, meet: needsMeet && meetRec ? meetRec.model.id : null });
    if (needsDict && dictRec) {
      const d = dictRec.model;
      void run(d.isDownloaded ? "models.selectDictation" : "models.downloadDictation", d.id).then((ok) => {
        if (!ok) setSetup(null);
      });
    }
  }, [needsDict, needsMeet, dictRec, meetRec, run]);

  const applying = setup !== null;
  // Nothing can run now: only meetings need changing and a recording is on.
  const blocked = !needsDict && locked;
  const toDownloadMB = combinedDownloadMB(dictRec?.model ?? null, meetRec?.model ?? null);

  let banner: ReactNode = null;
  if (models) {
    if (!dictRec && !meetRec) {
      banner = (
        <div className="sm-best">
          <div className="sm-best-w">
            <b>No local model supports {label} yet</b>
            <small>Choose Auto-detect to use a model that recognizes many languages.</small>
          </div>
        </div>
      );
    } else if (!needsDict && !needsMeet) {
      banner = (
        <div className="sm-best done" role="status">
          <span className="sm-best-ic" aria-hidden="true"><Icons.check /></span>
          <div className="sm-best-w">
            <b>You’re on the best setup for {label}</b>
            <small>{dictRec?.reason ?? meetRec?.reason}</small>
          </div>
        </div>
      );
    } else {
      const picks = [
        needsDict && dictRec ? `${modelName(dictRec.model)} for dictation` : null,
        needsMeet && meetRec ? `${modelName(meetRec.model)} for meetings` : null,
      ].filter(Boolean).join(" and ");
      banner = (
        <div className="sm-best">
          <div className="sm-best-w">
            <b>Recommended for {label}</b>
            <small>
              {picks}.{toDownloadMB > 0 ? ` ${formatMB(toDownloadMB)} to download.` : ""}
              {needsMeet && locked ? " Meetings can switch once the recording ends." : ""}
            </small>
          </div>
          <button
            type="button"
            className="btn p sm"
            disabled={applying || blocked || !s || dictBusy || meetingBusy || pending !== null}
            onClick={applyRecommended}
          >
            {applying ? "Setting up…" : "Use recommended"}
          </button>
        </div>
      );
    }
  }

  const dictMeta = (() => {
    if (!activeDict) return "Pick a model to start dictating.";
    if (activeDict.isDownloading) return activeDict.statusText || `Downloading… ${pct(activeDict.downloadProgress)}`;
    if (!activeDict.isDownloaded) return `Not downloaded · ${activeDict.sizeLabel}`;
    return [languageSummary(activeDict), activeDict.sizeLabel, activeDict.isLoaded ? "Ready" : null].filter(Boolean).join(" · ");
  })();

  const switchingId = waitingFor ?? (setup && !setup.dict ? setup.meet : null);
  const switching = switchingId ? models?.meeting.find((m) => m.id === switchingId) ?? null : null;
  const meetMeta = (() => {
    if (switching) {
      return switching.isDownloading
        ? `Downloading ${modelName(switching)}… ${pct(switching.downloadProgress)}`
        : `Switching to ${modelName(switching)}…`;
    }
    if (!activeMeet) return "Pick a model for meeting transcripts.";
    if (locked) return "Recording now. You can switch once it ends.";
    if (activeMeet.isDownloading) return `Downloading… ${pct(activeMeet.downloadProgress)}`;
    return [languageSummary(activeMeet), activeMeet.sizeLabel].filter(Boolean).join(" · ");
  })();

  return (
    <section className="col set-page sm-page">
      <SettingsHead title="Speech Models" sub={`Local models for dictation and meeting transcripts. Free, offline, and on ${thisDevice()}.`} onBack={onBack} />

      {(error || settingsError) && (
        <CardError text={error ?? settingsError ?? ""} onRetry={() => { reload(); if (settingsError) loadSettings(); }} />
      )}

      <div className="set-body">
        <SettingsSection bare id="sec-model-languages">
          <SettingsNavRow
            icon={<Icons.speech />}
            title="Languages"
            description={s
              ? `Recommendations and warnings below cover ${targets.length > 1 ? "all of them" : "it"}. Change them in Dictation.`
              : "The languages you dictate in. Change them in Dictation."}
            meta={s ? label : undefined}
            onClick={() => onOpenLanguages?.()}
          />
        </SettingsSection>

        <SettingsSection title="Your setup" description="The model doing each job, and the best fit for your languages.">
          {!models ? (
            <ListSkeleton rows={2} />
          ) : (
            <>
              {banner}
              <div className={"sm-slots" + (dictWarning ? "" : " set-flush")}>
                <SlotRow
                  kind="Dictation"
                  model={activeDict}
                  isBest={dictIsBest}
                  meta={dictMeta}
                  progress={activeDict?.isDownloading ? activeDict.downloadProgress : null}
                  error={activeDict?.error}
                  targets={targets}
                  switcher={
                    <Switcher
                      label="Dictation model"
                      value={activeDict?.id ?? ""}
                      models={models.dictation}
                      recId={dictRec?.model.id}
                      targets={targets}
                      disabled={applying || dictBusy || pending !== null}
                      onPick={pickDictation}
                    />
                  }
                />
                <SlotRow
                  kind="Meetings"
                  model={activeMeet}
                  isBest={meetIsBest && !switching}
                  meta={meetMeta}
                  progress={switching?.isDownloading ? switching.downloadProgress : null}
                  error={activeMeet?.error}
                  targets={targets}
                  switcher={
                    <Switcher
                      label="Meeting transcription model"
                      value={activeMeet?.id ?? ""}
                      models={models.meeting}
                      recId={meetRec?.model.id}
                      targets={targets}
                      disabled={applying || locked || meetingBusy || waitingFor !== null || pending !== null}
                      onPick={pickMeeting}
                    />
                  }
                />
              </div>
              {dictWarning && (
                <div className="set-warn lp-warn" role="status">
                  <span className="mdl-tag mismatch">Mismatch</span>
                  <span>{dictWarning}</span>
                </div>
              )}
            </>
          )}
        </SettingsSection>

        <Catalog
          title="Dictation models"
          desc="Turn what you say into text while you hold the key. Keep as many as you like and switch any time."
          models={models?.dictation ?? null}
          targets={targets}
          recId={dictRec?.model.id}
          row={(m, best) => dictationRow(m, best, lang, primed, api)}
        />

        <Catalog
          title="Meeting models"
          desc={locked ? "Stop the current recording to switch models." : "Write live captions and the final transcript for meetings and memos."}
          models={models?.meeting ?? null}
          targets={targets}
          recId={meetRec?.model.id}
          row={(m, best) => meetingRow(m, best, lang, primed, api)}
        />
      </div>
    </section>
  );
}
