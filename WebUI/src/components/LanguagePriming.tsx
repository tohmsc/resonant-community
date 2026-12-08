import type { ReactNode } from "react";
import type { FullSettings } from "../bridge";
import { Icons } from "./Icons";
import { SettingsRow, SettingsSection } from "./SettingsLayout";
import { languageLabel, normalizeLanguage, normalizePrimedLanguages } from "../modelRecommend";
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
  const active = (s?.transcriptionLanguage ?? "auto").trim().toLowerCase() || "auto";
  const patch: LanguagePatch = { primedLanguages: primed };
  if (active !== "auto" && before.includes(active) && !primed.includes(active)) {
    const slot = before.indexOf(active);
    const follow = primed[slot] ?? primed[0];
    if (follow) patch.transcriptionLanguage = follow;
  }
  return patch;
}

/** The one-click choices: Auto, the primed languages, and the current language if it isn't primed. */
export function nextDictationChoices(s: LangSettings | null): string[] {
  const primed = normalizePrimedLanguages(s?.primedLanguages);
  const active = (s?.transcriptionLanguage ?? "auto").trim().toLowerCase() || "auto";
  const out = ["auto", ...primed];
  if (!out.includes(active)) out.push(active);
  return out;
}

function LanguageSelect({
  label,
  value,
  options,
  exclude,
  disabled,
  noneLabel,
  onChange,
}: {
  label: string;
  value: string;
  options: readonly string[];
  exclude?: string;
  disabled?: boolean;
  noneLabel: string;
  onChange: (code: string) => void;
}) {
  const normalizedValue = value ? normalizeLanguage(value) : "";
  const selectedValue = normalizedValue === "auto" ? "" : normalizedValue;
  const normalizedExclude = exclude ? normalizeLanguage(exclude) : undefined;
  const codes: string[] = options.filter((c) => c !== normalizedExclude);
  if (selectedValue && !codes.includes(selectedValue)) codes.unshift(selectedValue);
  return (
    <span className="set-select-wrap">
      <select className="set-select" aria-label={label} disabled={disabled} value={selectedValue} onChange={(e) => onChange(e.target.value)}>
        <option value="">{noneLabel}</option>
        {codes.map((c) => <option key={c} value={c}>{languageLabel(c)}</option>)}
      </select>
      <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
    </span>
  );
}

/** The Languages section: the next dictation's language, and the two primed languages. */
export function LanguagePrimingSection({
  s,
  onUpdate,
  models,
  title = "Languages",
  description = "Prime up to two languages you switch between. Models and warnings then cover both.",
  warning,
  footer,
}: {
  s: LangSettings | null;
  onUpdate: (patch: LanguagePatch) => void;
  /** Registered models whose `supportedLanguages` should also appear in the pickers. */
  models?: readonly ModelWithLanguages[] | null;
  title?: string;
  description?: ReactNode;
  /** A mismatch between the model in use and these languages. */
  warning?: ReactNode;
  /** Extra rows under the slots (Speech Models puts its setup here). */
  footer?: ReactNode;
}) {
  const languageCodes = availableLanguageCodes(models);
  const primed = normalizePrimedLanguages(s?.primedLanguages);
  const active = normalizeLanguage(s?.transcriptionLanguage);
  const [first = "", second = ""] = primed;
  const setPrimed = (next: string[]) => onUpdate(primedLanguagesPatch(s, next));
  const quickHint = byPlatform(
    `Switch here, from the menu bar, the pill, or ${modShortcut("K")}.`,
    `Switch here, from the tray, or ${modShortcut("K")}.`,
  );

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
      {primed.length > 0 ? (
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
      ) : (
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
              {!languageCodes.includes(active) && active !== "auto" && (
                <option value={active}>{languageLabel(active)}</option>
              )}
              {languageCodes.map((c) => <option key={c} value={c}>{languageLabel(c)}</option>)}
            </select>
            <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
          </span>
        </SettingsRow>
      )}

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
          onChange={(code) => setPrimed(code ? [code, second] : second ? [second] : [])}
        />
      </SettingsRow>

      <SettingsRow
        title="Secondary language"
        description={
          second
            ? `Slot 2 · switch to ${languageLabel(second)} before you speak it.`
            : first
              ? "Prime a second language you switch to, like German next to English."
              : "Pick a primary language first."
        }
      >
        <LanguageSelect
          label="Secondary language"
          value={second}
          options={languageCodes}
          exclude={first || undefined}
          disabled={!s || !first}
          noneLabel={first ? "Add a language…" : "None"}
          onChange={(code) => setPrimed(code ? [first, code] : [first])}
        />
      </SettingsRow>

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
