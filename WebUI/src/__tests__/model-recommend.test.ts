import { describe, expect, it } from "vitest";
import type { DictationModel, MeetingModel } from "../bridge";
import {
  fitScore,
  languageCount,
  languageCoverage,
  languageGroup,
  languageLabel,
  modelSupportsLanguage,
  normalizeLanguage,
  recommendDictationModels,
  recommendMeetingModel,
} from "../modelRecommend";

const EN = ["en"];
const EU18 = ["en", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "uk", "sv", "da", "fi", "nb", "cs", "ro", "el", "hu"];
const EU25 = [...EU18, "bg", "hr", "et", "lt", "lv", "sk", "sl"];
const QWEN30 = [...EU18, "zh", "ja", "ko", "ar", "hi", "vi", "th", "id", "tr", "ms", "yue", "fa"];
const COHERE14 = ["en", "es", "fr", "de", "it", "pt", "ja", "zh", "ko", "ar", "nl", "pl", "ru", "tr"];
const COHERE2_14 = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"];

function dm(id: string, displayName: string, description: string, langs: string[], maker: string, downloaded = false): DictationModel {
  return {
    id, displayName, description, sizeBytes: 1, sizeLabel: "~1 MB", isActive: false, isDownloaded: downloaded,
    isLoaded: false, isDownloading: false, downloadProgress: downloaded ? 1 : 0, supportedLanguageCount: langs.length,
    supportsAutoLanguage: langs.length > 1, maker, supportedLanguages: langs,
  };
}

function mm(id: string, displayName: string, description: string, langs: string[], maker: string, extra: Partial<MeetingModel> = {}): MeetingModel {
  return {
    id, displayName, description, sizeLabel: "~1 MB", isActive: false, isDefault: false, isDownloaded: false,
    isDownloading: false, downloadProgress: 0, sharesMemory: false, maker, supportedLanguages: langs, ...extra,
  };
}

const DICTATION: DictationModel[] = [
  dm("parakeet-tdt-0.6b-v3", "Parakeet v3", "Best accuracy · Apple Neural Engine", EU18, "nvidia", true),
  dm("parakeet-ultra-0.6b", "Parakeet Ultra", "Higher-accuracy Parakeet · 25 languages", EU25, "nvidia", true),
  dm("parakeet-unified-en-1120", "Parakeet Unified (English)", "Best English streaming · transcribes while you speak", EN, "nvidia"),
  dm("nemotron-streaming-en-1120", "Nemotron Streaming (Beta)", "English · transcribes while you speak", EN, "nvidia"),
  dm("nemotron-unified-multilingual-int8", "Nemotron Unified (Beta)", "25 European languages · transcribes while you speak", EU25, "nvidia"),
  dm("bark-3.0-clean", "Bark 3.0 Clean (Beta)", "Fast clean English", EN, "fluid"),
  dm("qwen3-asr-0.6b", "Qwen3 ASR", "30 languages · Apple Neural Engine", QWEN30, "qwen"),
  dm("cohere-transcribe-q8", "Cohere Transcribe (Beta)", "14 languages", COHERE14, "cohere"),
];

const MEETING: MeetingModel[] = [
  mm("parakeet", "Parakeet TDT v3", "Best latency (~5 s captions).", EU18, "nvidia", { isDefault: true, isDownloaded: true, isActive: true }),
  mm("parakeetUltra", "Parakeet Ultra", "Higher accuracy across English and 25 languages.", EU25, "nvidia", { isDownloaded: true }),
  mm("nemotron35Lite", "Nemotron 3.5 Transcribe Lite", "Ultra-fast English with 40 ms word timings.", EN, "nvidia"),
  mm("qwen3", "Qwen3 ASR", "30 languages with strong multilingual accuracy.", QWEN30, "qwen"),
  mm("cohere", "Cohere Transcribe", "14 languages with highest local accuracy.", COHERE14, "cohere"),
];

describe("language helpers", () => {
  it("normalizes codes and regions", () => {
    expect(normalizeLanguage("en-US")).toBe("en");
    expect(normalizeLanguage("ZH_hans")).toBe("zh");
    expect(normalizeLanguage("")).toBe("auto");
    expect(normalizeLanguage(null)).toBe("auto");
    expect(normalizeLanguage("auto")).toBe("auto");
  });

  it("labels and groups languages", () => {
    expect(languageLabel("de")).toBe("German");
    expect(languageLabel("auto")).toBe("Auto-detect");
    expect(languageLabel("xx")).toBe("XX");
    expect(languageGroup("en")).toBe("english");
    expect(languageGroup("fr")).toBe("european");
    expect(languageGroup("ja")).toBe("global");
    expect(languageGroup(undefined)).toBe("auto");
  });

  it("describes coverage", () => {
    expect(languageCoverage(DICTATION[2]!)).toBe("English only");
    expect(languageCoverage({ id: "nl-only", displayName: "NL", isDownloaded: false, supportedLanguages: ["nl"] })).toBe("Dutch only");
    expect(languageCoverage(DICTATION[1]!)).toBe("25 languages");
    expect(languageCoverage({ id: "x", displayName: "X", isDownloaded: false })).toBe("");
  });
});

describe("modelSupportsLanguage", () => {
  it("uses the supported language list", () => {
    expect(modelSupportsLanguage(DICTATION[0]!, "de")).toBe(true);
    expect(modelSupportsLanguage(DICTATION[0]!, "ja")).toBe(false);
    expect(modelSupportsLanguage(DICTATION[6]!, "ja-JP")).toBe(true);
  });

  it("needs a multilingual model for auto-detect", () => {
    expect(modelSupportsLanguage(DICTATION[2]!, "auto")).toBe(false);
    expect(modelSupportsLanguage(DICTATION[0]!, "auto")).toBe(true);
    // Meeting models have no supportsAutoLanguage flag: infer from the list.
    expect(modelSupportsLanguage(MEETING[2]!, "auto")).toBe(false);
    expect(modelSupportsLanguage(MEETING[3]!, "auto")).toBe(true);
  });

  it("falls back to the language count when the list is missing", () => {
    const englishOnly = { id: "e", displayName: "E", isDownloaded: false, supportedLanguageCount: 1 };
    expect(modelSupportsLanguage(englishOnly, "en")).toBe(true);
    expect(modelSupportsLanguage(englishOnly, "fr")).toBe(false);
    expect(modelSupportsLanguage({ id: "u", displayName: "U", isDownloaded: false }, "fr")).toBe(true);
  });
});

describe("recommendDictationModels", () => {
  it("picks the English streaming model for English", () => {
    const r = recommendDictationModels(DICTATION, "en");
    expect(r?.model.id).toBe("parakeet-unified-en-1120");
    expect(r?.reason).toMatch(/English/);
    expect(r?.alternatives.length).toBeGreaterThan(0);
  });

  it("never prefers a beta over a stable model of the same fit", () => {
    const r = recommendDictationModels(DICTATION, "en");
    expect(r?.model.displayName).not.toMatch(/beta/i);
  });

  it("never prefers a downloaded beta over a compatible stable model", () => {
    const betaDownloaded = dm("nemotron-streaming-en-1120", "Nemotron Streaming (Beta)", "Ultra-fast English", EN, "nvidia", true);
    const stableNotDownloaded = dm("plain-stable", "Plain Stable", "Multilingual", EU18, "other", false);
    expect(recommendDictationModels([betaDownloaded, stableNotDownloaded], "en")?.model.id).toBe("plain-stable");
    expect(recommendDictationModels([betaDownloaded], "en")?.model.id).toBe("nemotron-streaming-en-1120");
  });

  it("picks a multilingual NVIDIA model for European languages", () => {
    const r = recommendDictationModels(DICTATION, "de");
    expect(r?.model.id).toBe("parakeet-ultra-0.6b");
    expect(r?.reason).toMatch(/German/);
    expect(r?.reason).toMatch(/Already on this Mac/);
  });

  it("picks Nemotron Unified for locked Ukrainian and Cyrillic languages it explicitly prompts for", () => {
    const uk = recommendDictationModels(DICTATION, "uk");
    expect(uk?.model.id).toBe("nemotron-unified-multilingual-int8");
    expect(uk?.reason).toMatch(/Prompts directly for Ukrainian/);
    expect(uk?.alternatives[0]?.id).toBe("parakeet-ultra-0.6b");

    const bg = recommendDictationModels(DICTATION, "bg");
    expect(bg?.model.id).toBe("nemotron-unified-multilingual-int8");

    const primedEnUk = recommendDictationModels(DICTATION, "uk", ["en", "uk"]);
    expect(primedEnUk?.model.id).toBe("nemotron-unified-multilingual-int8");

    const primedAutoUk = recommendDictationModels(DICTATION, "auto", ["en", "uk"]);
    expect(primedAutoUk?.model.id).toBe("nemotron-unified-multilingual-int8");
  });

  it("picks Qwen3 for Asian languages", () => {
    expect(recommendDictationModels(DICTATION, "ja")?.model.id).toBe("qwen3-asr-0.6b");
    expect(recommendDictationModels(DICTATION, "hi")?.model.id).toBe("qwen3-asr-0.6b");
  });

  it("picks a multilingual model for auto-detect", () => {
    const r = recommendDictationModels(DICTATION, "auto");
    expect(r?.model.supportsAutoLanguage).toBe(true);
    expect(r?.reason).toMatch(/Detects/);
  });

  it("prefers a downloaded model on a tie", () => {
    const a = dm("a", "Alpha", "x", QWEN30, "qwen");
    const b = dm("b", "Beta model", "x", QWEN30, "qwen", true);
    expect(recommendDictationModels([a, b], "ko")?.model.id).toBe("b");
  });

  it("returns null when nothing covers the language", () => {
    expect(recommendDictationModels(DICTATION.slice(0, 3), "ja")).toBeNull();
    expect(recommendDictationModels([], "en")).toBeNull();
  });
});

describe("recommendMeetingModel", () => {
  it("skips models this Mac can't run", () => {
    const models = MEETING.map((m) => (m.id === "qwen3" ? { ...m, unavailableReason: "Needs macOS 26" } : m));
    expect(fitScore(models[3]!, "ja")).toBe(-Infinity);
    expect(recommendMeetingModel(models, "ja")?.model.id).toBe("cohere");
  });

  it("picks Qwen3 for Chinese and an NVIDIA model for French", () => {
    expect(recommendMeetingModel(MEETING, "zh")?.model.id).toBe("qwen3");
    expect(recommendMeetingModel(MEETING, "fr")?.model.maker).toBe("nvidia");
  });

  it("picks the English specialist for English", () => {
    expect(recommendMeetingModel(MEETING, "en-GB")?.model.id).toBe("nemotron35Lite");
  });

  it("distinguishes unknown coverage from count-only metadata without claiming unverified languages", () => {
    const unknown = { id: "custom-a", displayName: "Custom A", isDownloaded: false };
    expect(languageCount(unknown)).toBe(0);
    expect(languageCoverage(unknown)).toBe("");

    const countOnly = {
      id: "custom-b",
      displayName: "Custom B",
      isDownloaded: true,
      supportedLanguageCount: 25,
      supportedLanguages: undefined,
    };
    expect(languageCount(countOnly)).toBe(25);
    expect(languageCoverage(countOnly)).toBe("25 languages");
    expect(countOnly.supportedLanguages).toBeUndefined();
  });
});

describe("Cohere Transcribe 2 Best fit ranking", () => {
  const DICTATION_WITH_C2: DictationModel[] = [
    ...DICTATION,
    dm("cohere-transcribe-2-nano-q8", "Cohere Transcribe 2 Nano", "14 languages · auto-detect · 10 ms timings", COHERE2_14, "cohere"),
    dm("cohere-transcribe-2-q8", "Cohere Transcribe 2", "14 languages · auto-detect · 10 ms timings", COHERE2_14, "cohere"),
  ];
  const MEETING_WITH_C2: MeetingModel[] = [
    ...MEETING,
    mm("cohere2Nano", "Cohere Transcribe 2 Nano", "Fast 450M multilingual model.", COHERE2_14, "cohere"),
    mm("cohere2", "Cohere Transcribe 2", "Highest-accuracy 2B Cohere model.", COHERE2_14, "cohere"),
  ];

  it("picks Cohere Transcribe 2 Nano as Best fit across its 14 languages and Auto-detect", () => {
    for (const lang of ["en", "de", "ja", "auto"]) {
      const dr = recommendDictationModels(DICTATION_WITH_C2, lang);
      expect(dr?.model.id).toBe("cohere-transcribe-2-nano-q8");
      expect(dr?.alternatives[0]?.id).toBe("cohere-transcribe-2-q8");

      const mr = recommendMeetingModel(MEETING_WITH_C2, lang);
      expect(mr?.model.id).toBe("cohere2Nano");
      expect(mr?.alternatives[0]?.id).toBe("cohere2");
    }
    expect(recommendDictationModels(DICTATION_WITH_C2, "en")?.reason).not.toContain("Neural Engine");
  });

  it("keeps downloaded Cohere Transcribe 2 as Best fit over undownloaded Nano", () => {
    const models = DICTATION_WITH_C2.map((m) => (m.id === "cohere-transcribe-2-q8" ? { ...m, isDownloaded: true } : m));
    expect(recommendDictationModels(models, "en")?.model.id).toBe("cohere-transcribe-2-q8");
    expect(recommendDictationModels(models, "ja")?.model.id).toBe("cohere-transcribe-2-q8");
  });

  it("ranks Cohere Transcribe 2 Nano (ANE) as a top alternative and prefers it when downloaded", () => {
    const withAne = [
      ...DICTATION_WITH_C2,
      dm("cohere-transcribe-2-nano-ane", "Cohere Transcribe 2 Nano (ANE)", "14 languages · auto-detect · Neural Engine", COHERE2_14, "cohere"),
    ];
    const rec = recommendDictationModels(withAne, "en");
    expect(rec?.model.id).toBe("cohere-transcribe-2-nano-q8");
    expect(rec?.alternatives.map((m) => m.id)).toEqual(["cohere-transcribe-2-q8", "cohere-transcribe-2-nano-ane"]);

    const withDownloadedAne = withAne.map((m) =>
      m.id === "cohere-transcribe-2-nano-ane" ? { ...m, isDownloaded: true } : m,
    );
    const downloadedRec = recommendDictationModels(withDownloadedAne, "en");
    expect(downloadedRec?.model.id).toBe("cohere-transcribe-2-nano-ane");
    expect(downloadedRec?.reason).toContain("Apple Neural Engine");
  });

  it("keeps Qwen3 and Parakeet Ultra as Best fit for languages outside Cohere 2 coverage", () => {
    expect(recommendDictationModels(DICTATION_WITH_C2, "hi")?.model.id).toBe("qwen3-asr-0.6b");
    expect(recommendDictationModels(DICTATION_WITH_C2, "sv")?.model.id).toBe("parakeet-ultra-0.6b");
    expect(recommendMeetingModel(MEETING_WITH_C2, "hi")?.model.id).toBe("qwen3");
  });
});
