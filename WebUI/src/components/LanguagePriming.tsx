import type { ReactNode } from "react";
import type { FullSettings } from "../bridge";
import { Icons } from "./Icons";
import { SettingsRow, SettingsSection } from "./SettingsLayout";
import {
  effectiveTargetLanguages,
  languageCoverage,
  languageLabel,
  normalizeLanguage,
  normalizePrimedLanguages,
  type SpeechModelLike,
} from "../modelRecommend";
import { MakerLogo } from "./MakerLogo";
import { LanguageChips, sortLanguagesForDisplay } from "./LanguageChips";

export { LanguageChips, sortLanguagesForDisplay } from "./LanguageChips";
import { byPlatform, modShortcut } from "../platform";

// Settings › Dictation and Settings › Speech Models › Languages.
//
// You prime up to two languages you switch between. The next dictation's
// language is then one click: [ Auto ] [ English ] [ German ]. So when you know
// you're about to speak German, one click primes it before you press the key.

/** Every language a dictation can be locked to, in the order the menus list them. */
export const LANGUAGE_CODES = [
  "en", "de", "fr", "es", "it", "pt", "nl", "sv", "da", "fi", "pl", "cs", "sk", "sl", "hr", "bs",
  "bg", "et", "lt", "lv", "mt", "el", "hu", "ro", "tr", "ru", "uk", "be", "sr",
  "ar", "hi", "ja", "ko", "zh", "yue", "th", "vi", "id", "ms", "fil", "fa", "mk",
] as const;

type ModelWithLanguages = { supportedLanguages?: readonly string[] };

/** Menu language codes: baseline `LANGUAGE_CODES` plus any extra codes reported by registered models. */
export function availableLanguageCodes(models?: readonly ModelWithLanguages[] | null): string[] {
  const seen = new Set<string>(LANGUAGE_CODES);
  const extras: string[] = [];
  for (const model of models ?? []) {
    for (const raw of model.supportedLanguages ?? []) {
      const code = normalizeLanguage(raw);
      if (code === "auto" || seen.has(code)) continue;
      seen.add(code);
      extras.push(code);
    }
  }
  extras.sort((a, b) => languageLabel(a).localeCompare(languageLabel(b)));
  return [...LANGUAGE_CODES, ...extras];
}

type LangSettings = Pick<FullSettings, "transcriptionLanguage" | "primedLanguages">;
export type LanguagePatch = { transcriptionLanguage?: string; primedLanguages?: string[] };

/** The patch for new primed languages. The next-dictation language follows a slot
 *  you changed (so German → French in slot 2 moves the switch to French); Auto stays Auto. */
export function primedLanguagesPatch(s: LangSettings | null, next: readonly string[]): LanguagePatch {
  const before = normalizePrimedLanguages(s?.primedLanguages);
  const primed = normalizePrimedLanguages(next);
  const activeBase = normalizeLanguage(s?.transcriptionLanguage);
  const beforeBases = before.map((c) => normalizeLanguage(c));
  const primedBases = primed.map((c) => normalizeLanguage(c));
  const patch: LanguagePatch = { primedLanguages: primed };
  if (activeBase !== "auto" && beforeBases.includes(activeBase) && !primedBases.includes(activeBase)) {
    const slot = beforeBases.indexOf(activeBase);
    const follow = primed[slot] ?? primed[0];
    if (follow) patch.transcriptionLanguage = follow;
  }
  return patch;
}

/** The one-click choices: Auto, the primed languages, and the current language if it isn't primed. */
export function nextDictationChoices(s: LangSettings | null): string[] {
  const seen = new Set<string>(["auto"]);
  const out = ["auto"];
  for (const raw of [...normalizePrimedLanguages(s?.primedLanguages), s?.transcriptionLanguage ?? "auto"]) {
    const c = raw.trim().toLowerCase();
    const base = normalizeLanguage(c);
    if (!c || seen.has(base)) continue;
    seen.add(base);
    out.push(c);
  }
  return out;
}

/** "Nemotron Unified (Beta)" → "Nemotron Unified". */
const modelShortName = (m: Pick<SpeechModelLike, "displayName">) => m.displayName.replace(/\s*\(beta\)\s*$/i, "");

/** How a picker splits its menu: the model's languages first, the rest after. */
type OptionGrouping = { supported: ReadonlySet<string>; label: string } | null;

function optionGrouping(model: SpeechModelLike | null | undefined): OptionGrouping {
  const supported = new Set(sortLanguagesForDisplay(model?.supportedLanguages ?? []));
  if (!model || supported.size === 0) return null;
  return { supported, label: `Supported by ${modelShortName(model)}` };
}

/** A picker's language options, in two groups when the menu holds both kinds. */
function LanguageOptions({ codes, grouping }: { codes: readonly string[]; grouping: OptionGrouping }) {
  const option = (c: string) => <option key={c} value={c}>{languageLabel(c)}</option>;
  const fits = grouping ? codes.filter((c) => grouping.supported.has(c)) : [];
  const rest = grouping ? codes.filter((c) => !grouping.supported.has(c)) : [];
  if (!grouping || fits.length === 0 || rest.length === 0) return <>{codes.map(option)}</>;
  return (
    <>
      <optgroup label={grouping.label}>{fits.map(option)}</optgroup>
      <optgroup label="Other languages">{rest.map(option)}</optgroup>
    </>
  );
}

function LanguageSelect({
  label,
  value,
  options,
  exclude,
  disabled,
  noneLabel,
  grouping = null,
  onChange,
}: {
  label: string;
  value: string;
  options: readonly string[];
  exclude?: string;
  disabled?: boolean;
  noneLabel: string;
  grouping?: OptionGrouping;
  onChange: (code: string) => void;
}) {
  const normalizedValue = value ? normalizeLanguage(value) : "";
  const selectedValue = normalizedValue === "auto" ? "" : normalizedValue;
  const normalizedExclude = exclude ? normalizeLanguage(exclude) : undefined;
  const codes: string[] = options.filter((c) => c !== normalizedExclude);
  const custom = selectedValue && !codes.includes(selectedValue) ? selectedValue : null;
  return (
    <span className="set-select-wrap">
      <select className="set-select" aria-label={label} disabled={disabled} value={selectedValue} onChange={(e) => onChange(e.target.value)}>
        <option value="">{noneLabel}</option>
        {custom && <option value={custom}>{languageLabel(custom)}</option>}
        <LanguageOptions codes={codes} grouping={grouping} />
      </select>
      <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
    </span>
  );
}

/** "Your languages are filled in." when any of them is in the model's list. */
function activeModelNote(codes: readonly string[], targets: readonly string[]): string {
  const known = new Set(sortLanguagesForDisplay(codes));
  return targets.some((t) => known.has(normalizeLanguage(t)))
    ? "The dictation model in use. Your languages are filled in."
    : "The dictation model in use.";
}

/** Inside the Languages card: the dictation model in use and every language it understands. */
export function ActiveModelLanguages({
  model,
  targets,
  onOpenSpeechModels,
}: {
  model: SpeechModelLike;
  targets: readonly string[];
  onOpenSpeechModels?: () => void;
}) {
  const coverage = languageCoverage(model);
  if (!coverage) return null;
  const name = modelShortName(model);
  const codes = model.supportedLanguages ?? [];
  const multi = sortLanguagesForDisplay(codes).length > 1;
  return (
    <div className="lp-model set-flush">
      <div className="lp-model-h">
        <MakerLogo model={model} />
        <div className="lp-model-w">
          <b>{name}<span className="lp-model-cov"> · {coverage}</span></b>
          <small>{multi ? activeModelNote(codes, targets) : "The dictation model in use."}</small>
        </div>
        {onOpenSpeechModels && (
          <button type="button" className="btn g sm sm-link" onClick={onOpenSpeechModels}>
            Change model<Icons.chev />
          </button>
        )}
      </div>
      {multi && <LanguageChips codes={codes} targets={targets} className="lp-langs" label={`Languages ${name} understands`} />}
    </div>
  );
}

/** "Primed" setup row: one-click next-dictation language, or the single picker when nothing is primed. */
function NextDictationRow({
  s,
  languageCodes,
  grouping,
  onUpdate,
}: {
  s: LangSettings | null;
  languageCodes: readonly string[];
  grouping: OptionGrouping;
  onUpdate: (patch: LanguagePatch) => void;
}) {
  const primed = normalizePrimedLanguages(s?.primedLanguages);
  const active = normalizeLanguage(s?.transcriptionLanguage);
  if (primed.length > 0) {
    const quickHint = byPlatform(
      `Switch here, from the menu bar, the pill, or ${modShortcut("K")}.`,
      `Switch here, from the tray, or ${modShortcut("K")}.`,
    );
    return (
      <SettingsRow title="Next dictation" description={quickHint} className="lp-next">
        <div className="set-seg lp-seg" role="group" aria-label="Next dictation language">
          {nextDictationChoices(s).map((code) => (
            <button
              key={code}
              type="button"
              className="set-seg-btn"
              aria-pressed={active === normalizeLanguage(code)}
              disabled={!s}
              onClick={() => { if (active !== normalizeLanguage(code)) onUpdate({ transcriptionLanguage: code }); }}
            >
              {code === "auto" ? "Auto" : languageLabel(code)}
            </button>
          ))}
        </div>
      </SettingsRow>
    );
  }
  const custom = !languageCodes.includes(active) && active !== "auto" ? active : null;
  return (
    <SettingsRow title="Dictation language" description="Auto-detect, or lock every dictation to one language.">
      <span className="set-select-wrap">
        <select
          className="set-select"
          aria-label="Dictation language"
          disabled={!s}
          value={active}
          onChange={(e) => onUpdate({ transcriptionLanguage: e.target.value })}
        >
          <option value="auto">Auto-detect</option>
          {custom && <option value={custom}>{languageLabel(custom)}</option>}
          <LanguageOptions codes={languageCodes} grouping={grouping} />
        </select>
        <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
      </span>
    </SettingsRow>
  );
}

const secondaryDescription = (first: string, second: string) =>
  second
    ? `Slot 2 · switch to ${languageLabel(second)} before you speak it.`
    : first
      ? "Prime a second language you switch to, like German next to English."
      : "Pick a primary language first.";

/** The Languages section: the next dictation's language, the two primed languages,
 *  and (when known) the dictation model in use with every language it understands. */
export function LanguagePrimingSection({
  s,
  onUpdate,
  models,
  activeModel,
  onOpenSpeechModels,
  title = "Languages",
  description = "Prime up to two languages you switch between. Models and warnings then cover both.",
  warning,
  footer,
}: {
  s: LangSettings | null;
  onUpdate: (patch: LanguagePatch) => void;
  /** Registered models whose `supportedLanguages` should also appear in the pickers. */
  models?: readonly ModelWithLanguages[] | null;
  /** The dictation model in use: its languages show in the card and lead each picker. */
  activeModel?: SpeechModelLike | null;
  /** "Change model" next to the model in use. */
  onOpenSpeechModels?: () => void;
  title?: string;
  description?: ReactNode;
  /** A mismatch between the model in use and these languages. */
  warning?: ReactNode;
  /** Extra rows under the slots (Speech Models puts its setup here). */
  footer?: ReactNode;
}) {
  const languageCodes = availableLanguageCodes(models);
  const grouping = optionGrouping(activeModel);
  const primed = normalizePrimedLanguages(s?.primedLanguages);
  const [first = "", second = ""] = primed;
  const setPrimed = (next: string[]) => onUpdate(primedLanguagesPatch(s, next));

  return (
    <SettingsSection
      title={title}
      description={description}
      id={`sec-${title.toLowerCase().replace(/[^a-z0-9]+/g, "-")}`}
      action={
        primed.length > 0 ? (
          <>
            {primed.length === 2 && (
              <button type="button" className="btn g sm" disabled={!s} onClick={() => setPrimed([second, first])}>
                <Icons.repeat />Swap
              </button>
            )}
            <button type="button" className="btn g sm" disabled={!s} onClick={() => setPrimed([])}>
              Clear
            </button>
          </>
        ) : undefined
      }
    >
      <NextDictationRow s={s} languageCodes={languageCodes} grouping={grouping} onUpdate={onUpdate} />

      <SettingsRow
        title="Primary language"
        description={first ? `Slot 1 · ${languageLabel(first)} is one click away.` : "The language you dictate in most."}
      >
        <LanguageSelect
          label="Primary language"
          value={first}
          options={languageCodes}
          exclude={second || undefined}
          disabled={!s}
          noneLabel="None"
          grouping={grouping}
          onChange={(code) => setPrimed(code ? [code, second] : second ? [second] : [])}
        />
      </SettingsRow>

      <SettingsRow title="Secondary language" description={secondaryDescription(first, second)}>
        <LanguageSelect
          label="Secondary language"
          value={second}
          options={languageCodes}
          exclude={first || undefined}
          disabled={!s || !first}
          noneLabel={first ? "Add a language…" : "None"}
          grouping={grouping}
          onChange={(code) => setPrimed(code ? [first, code] : [first])}
        />
      </SettingsRow>

      {activeModel && (
        <ActiveModelLanguages
          model={activeModel}
          targets={effectiveTargetLanguages(s?.transcriptionLanguage, s?.primedLanguages)}
          onOpenSpeechModels={onOpenSpeechModels}
        />
      )}
      {warning && (
        <div className="set-warn lp-warn" role="status">
          <span className="mdl-tag mismatch">Mismatch</span>
          <span>{warning}</span>
        </div>
      )}
      {footer}
    </SettingsSection>
  );
}

/** "English · German", "Auto-detect", for overview rows and summaries. */
export function primedSummary(s: LangSettings | null): string {
  const primed = normalizePrimedLanguages(s?.primedLanguages);
  if (primed.length) return primed.map((c) => languageLabel(c)).join(" · ");
  return languageLabel(s?.transcriptionLanguage ?? "auto");
}
