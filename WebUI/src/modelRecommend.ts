import type { DictationModel, MeetingModel } from "./bridge";
import { byPlatform, thisDevice } from "./platform";

// Which local speech model fits the language you speak. Pure functions so the
// Speech Models screen and Settings › Meetings agree, and tests can pin them.

/** The fields a recommendation reads; DictationModel and MeetingModel both fit. */
export interface SpeechModelLike {
  id: string;
  displayName: string;
  description?: string;
  maker?: string;
  supportedLanguages?: string[];
  supportedLanguageCount?: number;
  supportsAutoLanguage?: boolean;
  isDownloaded: boolean;
  isDefault?: boolean;
  unavailableReason?: string | null;
}

export interface Recommendation<M extends SpeechModelLike> {
  model: M;
  /** One plain-English line on why it fits. */
  reason: string;
  /** The next best fits, best first (at most two). */
  alternatives: M[];
}

export type LanguageGroup = "auto" | "english" | "european" | "global";

const LABELS: Record<string, string> = {
  auto: "Auto-detect", en: "English", de: "German", fr: "French", es: "Spanish", it: "Italian",
  pt: "Portuguese", nl: "Dutch", sv: "Swedish", da: "Danish", fi: "Finnish", nb: "Norwegian", no: "Norwegian",
  pl: "Polish", cs: "Czech", sk: "Slovak", sl: "Slovenian", hr: "Croatian", bg: "Bulgarian", et: "Estonian",
  lt: "Lithuanian", lv: "Latvian", el: "Greek", hu: "Hungarian", ro: "Romanian", ru: "Russian", uk: "Ukrainian",
  mk: "Macedonian", tr: "Turkish", ar: "Arabic", hi: "Hindi", ja: "Japanese", ko: "Korean", zh: "Chinese",
  yue: "Cantonese", th: "Thai", vi: "Vietnamese", id: "Indonesian", ms: "Malay", fil: "Filipino", fa: "Persian",
  he: "Hebrew", bs: "Bosnian", be: "Belarusian", sr: "Serbian", mt: "Maltese", is: "Icelandic", ga: "Irish",
  ca: "Catalan", gl: "Galician", eu: "Basque", sq: "Albanian",
};

const EUROPEAN = new Set([
  "de", "fr", "es", "it", "pt", "nl", "sv", "da", "fi", "nb", "no", "pl", "cs", "sk", "sl", "hr", "bg",
  "et", "lt", "lv", "el", "hu", "ro", "ru", "uk", "mk", "bs", "be", "sr", "mt", "is", "ga", "ca", "gl", "eu", "sq",
]);

/** "en-US" → "en", "" / null → "auto". */
export function normalizeLanguage(code: string | null | undefined): string {
  const c = (code ?? "").trim().toLowerCase();
  if (!c || c === "auto") return "auto";
  return c.split(/[-_]/)[0] || "auto";
}

export function languageLabel(code: string | null | undefined): string {
  const c = normalizeLanguage(code);
  return LABELS[c] ?? c.toUpperCase();
}

export function languageGroup(code: string | null | undefined): LanguageGroup {
  const c = normalizeLanguage(code);
  if (c === "auto") return "auto";
  if (c === "en") return "english";
  if (EUROPEAN.has(c)) return "european";
  return "global";
}

function uniqueLanguages(m: SpeechModelLike): string[] {
  return Array.from(new Set((m.supportedLanguages ?? []).map((c) => normalizeLanguage(c)).filter((c) => c !== "auto")));
}

/** How many languages a model covers (0 when unknown). */
export function languageCount(m: SpeechModelLike): number {
  const unique = uniqueLanguages(m);
  if (unique.length) return unique.length;
  return m.supportedLanguageCount ?? 0;
}

const isEnglishOnly = (m: SpeechModelLike) => {
  const unique = uniqueLanguages(m);
  if (unique.length) return unique.length === 1 && unique[0] === "en";
  return m.supportedLanguageCount === 1;
};

/** "English only", "Dutch only", "25 languages", or "" when unknown. */
export function languageCoverage(m: SpeechModelLike): string {
  const unique = uniqueLanguages(m);
  if (unique.length === 1) return `${languageLabel(unique[0])} only`;
  if (unique.length > 1) return `${unique.length} languages`;
  const n = m.supportedLanguageCount ?? 0;
  if (n === 1) return "English only";
  return n > 1 ? `${n} languages` : "";
}

export const isBeta = (m: SpeechModelLike) => /\(beta\)/i.test(m.displayName);

const isStreaming = (m: SpeechModelLike) =>
  /stream|while you speak|latency|ultra-fast|unified/i.test(`${m.displayName} ${m.description ?? ""}`);

/** Can this model transcribe `lang`? "auto" needs a multilingual model with detection. */
export function modelSupportsLanguage(m: SpeechModelLike, lang: string | null | undefined): boolean {
  const c = normalizeLanguage(lang);
  if (c === "auto") {
    if (m.supportsAutoLanguage !== undefined) return m.supportsAutoLanguage;
    return languageCount(m) > 1;
  }
  if (m.supportedLanguages?.length) return m.supportedLanguages.some((l) => normalizeLanguage(l) === c);
  if (m.supportedLanguageCount === 1) return c === "en";
  // Unknown coverage: don't rule it out.
  return true;
}

const usable = (m: SpeechModelLike) => !m.unavailableReason;
const COHERE2_NANO_IDS = new Set(["cohere-transcribe-2-nano-q8", "cohere2Nano"]);
const COHERE2_NANO_ANE_IDS = new Set(["cohere-transcribe-2-nano-ane", "cohere2NanoANE"]);
const COHERE2_LARGE_IDS = new Set(["cohere-transcribe-2-q8", "cohere2"]);
/** Cyrillic languages where script-only filters (Parakeet v3/Ultra) cannot
 *  separate sibling languages (e.g. Ukrainian vs. Russian). */
const CYRILLIC = new Set(["uk", "ru", "bg", "be", "sr"]);
/** Models that accept an explicit per-language prompt for Cyrillic languages. */
const LANGUAGE_PROMPTED_CYRILLIC_IDS = new Set(["nemotron-unified-multilingual-int8"]);
const promptsCyrillicLanguage = (m: SpeechModelLike, lang: string | null | undefined) =>
  LANGUAGE_PROMPTED_CYRILLIC_IDS.has(m.id) && CYRILLIC.has(normalizeLanguage(lang)) && modelSupportsLanguage(m, lang);
const cohere2Bonus = (id: string) =>
  COHERE2_NANO_IDS.has(id)
    ? 36
    : COHERE2_LARGE_IDS.has(id)
      ? 34
      : COHERE2_NANO_ANE_IDS.has(id)
        ? 33
        : 0;

function makerOf(m: SpeechModelLike): string {
  if (m.maker) return m.maker.toLowerCase();
  const s = `${m.id} ${m.displayName}`.toLowerCase();
  if (/parakeet|nemotron|canary/.test(s)) return "nvidia";
  if (/qwen/.test(s)) return "qwen";
  if (/cohere/.test(s)) return "cohere";
  return "";
}

/** Higher is a better fit for `lang`; -Infinity when it can't do the job. */
export function fitScore(m: SpeechModelLike, lang: string | null | undefined): number {
  if (!usable(m) || !modelSupportsLanguage(m, lang)) return -Infinity;
  const group = languageGroup(lang);
  const maker = makerOf(m);
  let score = 0;
  const explicitCyrillic = promptsCyrillicLanguage(m, lang);
  if (isBeta(m) && !explicitCyrillic) score -= 30;
  if (m.isDownloaded) score += 8;
  if (m.isDefault) score += 2;
  const c2 = cohere2Bonus(m.id);
  if (c2 > 0) return score + c2;
  switch (group) {
    case "english":
      if (isEnglishOnly(m)) score += 20;
      if (isStreaming(m)) score += 6;
      if (maker === "nvidia") score += 4;
      break;
    case "european":
      if (maker === "nvidia") score += 15;
      if (explicitCyrillic) score += 16;
      if (/ultra|higher accuracy/i.test(`${m.displayName} ${m.description ?? ""}`)) score += 3;
      break;
    case "global":
      if (maker === "qwen") score += 15;
      if (maker === "cohere") score += 10;
      break;
    case "auto":
      score += Math.min(languageCount(m), 30) / 3;
      if (maker === "nvidia") score += 4;
      if (/ultra|higher accuracy/i.test(`${m.displayName} ${m.description ?? ""}`)) score += 3;
      break;
  }
  return score;
}

function englishReason(m: SpeechModelLike): string {
  if (COHERE2_NANO_IDS.has(m.id)) return "Fast, accurate English with auto-detect and 10 ms timings.";
  if (COHERE2_NANO_ANE_IDS.has(m.id)) return "Ultra-light English on the Apple Neural Engine with auto-detect and low memory use.";
  if (COHERE2_LARGE_IDS.has(m.id)) return "Highest-accuracy English with auto-detect and 10 ms timings.";
  if (isEnglishOnly(m) && isStreaming(m)) return "Built for English and writes as you speak, with the lowest lag.";
  if (isEnglishOnly(m)) return "Tuned for English only, so it’s fast and precise.";
  return byPlatform("Fast, accurate English on the Neural Engine.", "Fast, accurate English, right on your PC.");
}

function reasonFor(m: SpeechModelLike, lang: string | null | undefined): string {
  const label = languageLabel(lang);
  const n = languageCount(m);
  let why: string;
  switch (languageGroup(lang)) {
    case "english":
      why = englishReason(m);
      break;
    case "european":
      why = promptsCyrillicLanguage(m, lang)
        ? `Prompts directly for ${label}${n > 1 ? ` across ${n} languages` : ""}, avoiding Cyrillic language mix-ups.`
        : `Strong ${label} accuracy${n > 1 ? `, with ${n} languages covered` : ""}.`;
      break;
    case "global":
      why = `Understands ${label}${n > 1 ? ` among ${n} languages` : ""}, including Asian and Middle Eastern languages.`;
      break;
    default:
      why = `Detects the language on its own${n > 1 ? ` across ${n} languages` : ""}.`;
  }
  return m.isDownloaded ? `${why} Already on ${thisDevice()}.` : why;
}

// ── primed languages ──────────────────────────────────────────────────────
// You can prime up to two languages you switch between (say English and German).
// Recommendations then need a model that covers both, and a model that can't is
// flagged, so a German sentence never lands in an English-only model.

/** At most two primed language codes: trimmed, lowercased, no "auto", no repeats. */
export function normalizePrimedLanguages(codes?: readonly (string | null | undefined)[] | null): string[] {
  const out: string[] = [];
  for (const raw of codes ?? []) {
    const c = String(raw ?? "").trim().toLowerCase();
    if (!c || c === "auto" || out.includes(c)) continue;
    out.push(c);
    if (out.length === 2) break;
  }
  return out;
}

/** Every concrete language you dictate in: the active one (unless Auto-detect), then the primed ones. */
export function effectiveTargetLanguages(activeLanguage?: string | null, primedLanguages?: readonly string[] | null): string[] {
  const out: string[] = [];
  const add = (code: string | null | undefined) => {
    const c = normalizeLanguage(code);
    if (c !== "auto" && !out.includes(c)) out.push(c);
  };
  add(activeLanguage);
  for (const p of normalizePrimedLanguages(primedLanguages)) add(p);
  return out;
}

/** Can this model transcribe every one of `codes` ("auto" means it must detect the language)? */
export function modelSupportsAllLanguages(m: SpeechModelLike, codes: readonly string[]): boolean {
  return codes.every((c) => modelSupportsLanguage(m, c));
}

/** The codes a model must cover: Auto-detect (when active) plus every target language. */
function requiredLanguages(activeLanguage?: string | null, primedLanguages?: readonly string[] | null): string[] {
  const targets = effectiveTargetLanguages(activeLanguage, primedLanguages);
  return normalizeLanguage(activeLanguage) === "auto" && targets.length > 0 ? ["auto", ...targets] : targets;
}

/** "English", "English and German". */
function joinLabels(codes: readonly string[]): string {
  const labels = codes.map((c) => languageLabel(c));
  return labels.length <= 1 ? (labels[0] ?? "") : `${labels.slice(0, -1).join(", ")} and ${labels.at(-1)}`;
}

const promptsAnyCyrillic = (m: SpeechModelLike, codes: readonly string[]) =>
  codes.some((c) => promptsCyrillicLanguage(m, c));

function rank<M extends SpeechModelLike>(
  models: M[],
  score: (m: M) => number,
  exemptBeta: (m: M) => boolean = () => false,
) {
  return models
    .map((m, i) => ({ m, i, s: score(m), beta: isBeta(m) && !exemptBeta(m) }))
    .filter((x) => x.s > -Infinity)
    .sort((a, b) => Number(a.beta) - Number(b.beta) || b.s - a.s || Number(b.m.isDownloaded) - Number(a.m.isDownloaded) || a.i - b.i);
}

function recommend<M extends SpeechModelLike>(
  models: M[],
  lang: string | null | undefined,
  primedLanguages?: readonly string[] | null,
): Recommendation<M> | null {
  const required = requiredLanguages(lang, primedLanguages);
  // Two or more languages to cover (or Auto-detect plus one): the model must handle all of them.
  if (required.length > 1) {
    const ranked = rank(
      models,
      (m) => {
        if (!modelSupportsAllLanguages(m, required)) return -Infinity;
        let total = required.reduce((sum, c) => sum + fitScore(m, c), 0);
        if (promptsAnyCyrillic(m, required)) {
          if (isBeta(m)) {
            const nonCyrillicCount = required.filter((c) => !promptsCyrillicLanguage(m, c)).length;
            total += 30 * nonCyrillicCount;
          }
          total += 20;
        }
        return total;
      },
      (m) => promptsAnyCyrillic(m, required),
    );
    const best = ranked[0];
    if (best) {
      const targets = required.filter((c) => c !== "auto");
      const why = `Covers ${joinLabels(targets)}${required.includes("auto") ? " and detects which one you speak" : ""}, so you can switch without changing models.`;
      return {
        model: best.m,
        reason: best.m.isDownloaded ? `${why} Already on ${thisDevice()}.` : why,
        alternatives: ranked.slice(1, 3).map((x) => x.m),
      };
    }
    // Nothing covers every primed language: fall back to the active one alone.
  }
  const ranked = rank(
    models,
    (m) => fitScore(m, lang),
    (m) => promptsCyrillicLanguage(m, lang),
  );
  const best = ranked[0];
  if (!best) return null;
  return { model: best.m, reason: reasonFor(best.m, lang), alternatives: ranked.slice(1, 3).map((x) => x.m) };
}

/** The best dictation model for the spoken language (and any primed languages), or null when none covers it. */
export const recommendDictationModel = <M extends DictationModel>(
  models: M[], activeLanguage: string | null | undefined, primedLanguages?: readonly string[] | null,
): Recommendation<M> | null => recommend(models, activeLanguage, primedLanguages);

/** Older name for {@link recommendDictationModel}. */
export const recommendDictationModels = recommendDictationModel;

/** The best meeting transcription model for the spoken language (and any primed languages), or null when none covers it. */
export const recommendMeetingModel = <M extends MeetingModel>(
  models: M[], activeLanguage: string | null | undefined, primedLanguages?: readonly string[] | null,
): Recommendation<M> | null => recommend(models, activeLanguage, primedLanguages);

/** One plain sentence when `model` can't handle the language you'll speak next or a
 *  language you primed (an English-only model with German primed, say); null when it fits. */
export function dictationModelLanguageWarning(
  model: SpeechModelLike | null | undefined,
  activeLanguage: string | null | undefined,
  best?: Recommendation<SpeechModelLike> | null,
  primedLanguages?: readonly string[] | null,
): string | null {
  if (!model) return null;
  const required = requiredLanguages(activeLanguage, primedLanguages);
  const missing = required.filter((c) => !modelSupportsLanguage(model, c));
  if (missing.length === 0) return null;
  const name = model.displayName.replace(/\s*\(beta\)\s*/i, "").trim();
  const missingLangs = missing.filter((c) => c !== "auto");
  const missingAuto = missing.includes("auto");
  let text = isEnglishOnly(model) && missingLangs.length
    ? `${name} only understands English, so ${joinLabels(missingLangs)} won’t come out right`
    : missingLangs.length
      ? `${name} doesn’t support ${joinLabels(missingLangs)}`
      : `${name} can’t detect the language on its own`;
  if (missingLangs.length && missingAuto) text += " and can’t detect the language on its own";
  text += ".";
  if (best && best.model.id !== model.id) {
    const targets = required.filter((c) => c !== "auto");
    const bestName = best.model.displayName.replace(/\s*\(beta\)\s*/i, "").trim();
    text += ` ${bestName} covers ${joinLabels(targets) || "every language"}${required.includes("auto") ? " with Auto-detect" : ""}.`;
  }
  return text;
}
