// @vitest-environment node
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { DictationModel, MeetingModel } from "../bridge";
import {
  dictationModelLanguageWarning,
  effectiveTargetLanguages,
  modelSupportsAllLanguages,
  normalizePrimedLanguages,
  recommendDictationModel,
  recommendDictationModels,
  recommendMeetingModel,
} from "../modelRecommend";
import {
  availableLanguageCodes,
  LANGUAGE_CODES,
  LanguagePrimingSection,
  nextDictationChoices,
  primedLanguagesPatch,
  primedSummary,
} from "../components/LanguagePriming";

// Primed languages: you prime up to two languages you switch between (English
// and German, say). Recommendations then need a model that covers both, an
// English-only model is flagged, and the next dictation's language is one click.

const EN = ["en"];
const EU18 = ["en", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "uk", "sv", "da", "fi", "nb", "cs", "ro", "el", "hu"];
const EU25 = [...EU18, "bg", "hr", "et", "lt", "lv", "sk", "sl"];
const QWEN30 = [...EU18, "zh", "ja", "ko", "ar", "hi", "vi", "th", "id", "tr", "ms", "yue", "fa"];

function dm(id: string, displayName: string, description: string, langs: string[], maker: string, downloaded = false): DictationModel {
  return {
    id, displayName, description, sizeBytes: 1, sizeLabel: "~1 MB", isActive: false, isDownloaded: downloaded,
    isLoaded: false, isDownloading: false, downloadProgress: downloaded ? 1 : 0, supportedLanguageCount: langs.length,
    supportsAutoLanguage: langs.length > 1, maker, supportedLanguages: langs,
  };
}

function mm(id: string, displayName: string, langs: string[], maker: string, extra: Partial<MeetingModel> = {}): MeetingModel {
  return {
    id, displayName, description: "", sizeLabel: "~1 MB", isActive: false, isDefault: false, isDownloaded: false,
    isDownloading: false, downloadProgress: 0, sharesMemory: false, maker, supportedLanguages: langs, ...extra,
  };
}

const ENGLISH_ONLY = dm("parakeet-unified-en-1120", "Parakeet Unified (English)", "Best English streaming · transcribes while you speak", EN, "nvidia");
const DICTATION: DictationModel[] = [
  dm("parakeet-tdt-0.6b-v3", "Parakeet v3", "Best accuracy · Apple Neural Engine", EU18, "nvidia", true),
  dm("parakeet-ultra-0.6b", "Parakeet Ultra", "Higher-accuracy Parakeet · 25 languages", EU25, "nvidia", true),
  ENGLISH_ONLY,
  dm("qwen3-asr-0.6b", "Qwen3 ASR", "30 languages · Apple Neural Engine", QWEN30, "qwen"),
];
const MEETING: MeetingModel[] = [
  mm("nemotron35Lite", "Nemotron 3.5 Transcribe Lite", EN, "nvidia", { isDownloaded: true, isActive: true }),
  mm("parakeet", "Parakeet TDT v3", EU18, "nvidia", { isDefault: true }),
  mm("qwen3", "Qwen3 ASR", QWEN30, "qwen"),
];

describe("normalizePrimedLanguages", () => {
  it("trims, lowercases, drops empty and auto, dedupes and keeps at most two", () => {
    expect(normalizePrimedLanguages(["  EN ", "de", "en", "auto", "", "fr"])).toEqual(["en", "de"]);
    expect(normalizePrimedLanguages(["AUTO", " "])).toEqual([]);
    expect(normalizePrimedLanguages(undefined)).toEqual([]);
    expect(normalizePrimedLanguages(null)).toEqual([]);
    expect(normalizePrimedLanguages(["ja"])).toEqual(["ja"]);
  });
});

describe("effectiveTargetLanguages", () => {
  it("lists the active language first, then the primed ones, without auto or repeats", () => {
    expect(effectiveTargetLanguages("de", ["en", "de"])).toEqual(["de", "en"]);
    expect(effectiveTargetLanguages("auto", ["en", "de"])).toEqual(["en", "de"]);
    expect(effectiveTargetLanguages("en-US", [])).toEqual(["en"]);
    expect(effectiveTargetLanguages("auto")).toEqual([]);
  });
});

describe("modelSupportsAllLanguages", () => {
  it("needs every language (and detection for auto)", () => {
    expect(modelSupportsAllLanguages(DICTATION[0]!, ["en", "de"])).toBe(true);
    expect(modelSupportsAllLanguages(ENGLISH_ONLY, ["en", "de"])).toBe(false);
    expect(modelSupportsAllLanguages(ENGLISH_ONLY, ["auto"])).toBe(false);
    expect(modelSupportsAllLanguages(ENGLISH_ONLY, [])).toBe(true);
  });
});

describe("recommendations with primed languages", () => {
  it("keeps the single-language pick when nothing is primed (backward compatible)", () => {
    expect(recommendDictationModel(DICTATION, "en")?.model.id).toBe("parakeet-unified-en-1120");
    expect(recommendDictationModels(DICTATION, "en")?.model.id).toBe("parakeet-unified-en-1120");
    expect(recommendDictationModel(DICTATION, "en", [])?.model.id).toBe("parakeet-unified-en-1120");
  });

  it("recommends a model covering English and German when both are primed", () => {
    const r = recommendDictationModel(DICTATION, "en", ["en", "de"]);
    expect(r).not.toBeNull();
    expect(r!.model.id).not.toBe("parakeet-unified-en-1120");
    expect(modelSupportsAllLanguages(r!.model, ["en", "de"])).toBe(true);
    expect(r!.model.id).toBe("parakeet-ultra-0.6b");
    expect(r!.reason).toContain("English and German");
    expect(r!.alternatives.every((m) => modelSupportsAllLanguages(m, ["en", "de"]))).toBe(true);
  });

  it("also requires auto-detect when the next dictation is Auto", () => {
    const r = recommendDictationModel(DICTATION, "auto", ["en", "de"]);
    expect(r!.model.supportsAutoLanguage).toBe(true);
    expect(modelSupportsAllLanguages(r!.model, ["auto", "en", "de"])).toBe(true);
    expect(r!.reason).toContain("detects which one you speak");
  });

  it("picks a multilingual meeting model for two primed languages", () => {
    expect(recommendMeetingModel(MEETING, "en")?.model.id).toBe("nemotron35Lite");
    const r = recommendMeetingModel(MEETING, "en", ["en", "de"]);
    expect(r && modelSupportsAllLanguages(r.model, ["en", "de"])).toBe(true);
  });

  it("falls back to the active language when no model covers every primed language", () => {
    const onlyEnglish = [ENGLISH_ONLY];
    expect(recommendDictationModel(onlyEnglish, "en", ["en", "de"])?.model.id).toBe("parakeet-unified-en-1120");
  });
});

describe("dictationModelLanguageWarning", () => {
  it("warns when an English-only model is in use while German is primed", () => {
    const best = recommendDictationModel(DICTATION, "en", ["en", "de"]);
    const w = dictationModelLanguageWarning(ENGLISH_ONLY, "en", best, ["en", "de"]);
    expect(w).toContain("only understands English");
    expect(w).toContain("German");
    expect(w).toContain("Parakeet Ultra");
  });

  it("warns about detection when Auto is the next language", () => {
    expect(dictationModelLanguageWarning(ENGLISH_ONLY, "auto", null, [])).toBeNull();
    expect(dictationModelLanguageWarning(ENGLISH_ONLY, "auto", null, ["en"])).toContain("can’t detect the language");
  });

  it("stays quiet when the model fits, or with no model", () => {
    expect(dictationModelLanguageWarning(ENGLISH_ONLY, "en", null)).toBeNull();
    expect(dictationModelLanguageWarning(DICTATION[1], "en", null, ["en", "de"])).toBeNull();
    expect(dictationModelLanguageWarning(null, "de", null, ["en", "de"])).toBeNull();
  });
});

describe("primed language settings", () => {
  it("moves the next-dictation language with the slot you change, and keeps Auto", () => {
    const s = { transcriptionLanguage: "de", primedLanguages: ["en", "de"] };
    expect(primedLanguagesPatch(s, ["en", "fr"])).toEqual({ primedLanguages: ["en", "fr"], transcriptionLanguage: "fr" });
    expect(primedLanguagesPatch(s, ["de", "en"])).toEqual({ primedLanguages: ["de", "en"] });
    expect(primedLanguagesPatch({ transcriptionLanguage: "auto", primedLanguages: ["en", "de"] }, ["en"])).toEqual({ primedLanguages: ["en"] });
    expect(primedLanguagesPatch(s, [])).toEqual({ primedLanguages: [] });
    expect(primedLanguagesPatch(s, ["EN", "en", "it", "fr"])).toEqual({ primedLanguages: ["en", "it"], transcriptionLanguage: "it" });
  });

  it("offers Auto plus each primed language (and the current one) as one-click choices", () => {
    expect(nextDictationChoices({ transcriptionLanguage: "en", primedLanguages: ["en", "de"] })).toEqual(["auto", "en", "de"]);
    expect(nextDictationChoices({ transcriptionLanguage: "fr", primedLanguages: ["en"] })).toEqual(["auto", "en", "fr"]);
    expect(primedSummary({ transcriptionLanguage: "auto", primedLanguages: ["en", "de"] })).toBe("English · German");
    expect(primedSummary({ transcriptionLanguage: "de", primedLanguages: [] })).toBe("German");
  });

  it("renders [Auto] [English] [German] when two languages are primed", () => {
    const html = renderToStaticMarkup(
      createElement(LanguagePrimingSection, { s: { transcriptionLanguage: "de", primedLanguages: ["en", "de"] }, onUpdate: () => {} }),
    );
    expect(html).toContain('aria-label="Next dictation language"');
    const pressed = [...html.matchAll(/aria-pressed="true"[^>]*>([^<]+)</g)].map((m) => m[1]);
    expect(pressed).toEqual(["German"]);
    for (const label of [">Auto<", ">English<", ">German<", "Primary language", "Secondary language", "Swap", "Clear"]) {
      expect(html).toContain(label);
    }
    expect(html).not.toMatch(/[✨★✦⭐]/);
  });

  it("falls back to one language picker and a prompt to prime a second", () => {
    const html = renderToStaticMarkup(
      createElement(LanguagePrimingSection, { s: { transcriptionLanguage: "en", primedLanguages: ["en"] }, onUpdate: () => {} }),
    );
    expect(html).toContain("Prime a second language");
    const none = renderToStaticMarkup(
      createElement(LanguagePrimingSection, { s: { transcriptionLanguage: "auto", primedLanguages: [] }, onUpdate: () => {} }),
    );
    expect(none).toContain('aria-label="Dictation language"');
    expect(none).not.toContain("Swap");
  });

  it("shows a model mismatch warning when one is passed", () => {
    const html = renderToStaticMarkup(
      createElement(LanguagePrimingSection, {
        s: { transcriptionLanguage: "en", primedLanguages: ["en", "de"] },
        onUpdate: () => {},
        warning: "Parakeet Unified (English) only understands English.",
      }),
    );
    expect(html).toContain("mdl-tag mismatch");
    expect(html).toContain("only understands English");
  });

  it("includes Ukrainian and all supported European languages in the pickers and merges model-reported codes", () => {
    for (const code of ["uk", "bg", "et", "hr", "lt", "lv", "mt", "sk", "sl", "be", "bs", "sr"]) {
      expect(LANGUAGE_CODES).toContain(code);
    }
    const merged = availableLanguageCodes([
      { supportedLanguages: ["en", "uk", "ca", "is", "auto", "UK"] },
    ]);
    expect(merged).toContain("uk");
    expect(merged).toContain("ca");
    expect(merged).toContain("is");
    expect(merged).not.toContain("auto");
    expect(merged.filter((c) => c === "uk")).toHaveLength(1);

    const html = renderToStaticMarkup(
      createElement(LanguagePrimingSection, {
        s: { transcriptionLanguage: "auto", primedLanguages: [] },
        models: [{ supportedLanguages: ["uk", "ca"] }],
        onUpdate: () => {},
      }),
    );
    expect(html).toContain('<option value="uk">Ukrainian</option>');
    expect(html).toContain('<option value="ca">Catalan</option>');

    const regionalHtml = renderToStaticMarkup(
      createElement(LanguagePrimingSection, {
        s: { transcriptionLanguage: "uk-UA", primedLanguages: [] },
        onUpdate: () => {},
      }),
    );
    expect(regionalHtml.match(/>Ukrainian</g)?.length).toBe(3);
    const regionalPrimedHtml = renderToStaticMarkup(
      createElement(LanguagePrimingSection, {
        s: { transcriptionLanguage: "uk-UA", primedLanguages: ["uk-UA"] },
        onUpdate: () => {},
      }),
    );
    const secondarySelect = regionalPrimedHtml.match(/aria-label="Secondary language"[\s\S]*?<\/select>/)?.[0] ?? "";
    expect(secondarySelect).not.toContain('value="uk"');
  });
});
