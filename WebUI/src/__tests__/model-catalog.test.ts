// @vitest-environment node
import { describe, expect, it } from "vitest";
import {
  byNewest,
  combinedDownloadMB,
  formatReleased,
  meetingBackendOf,
  parseSizeLabelMB,
  releasedOn,
  sharedWeightsOf,
  speechBackendOf,
} from "../modelCatalog";

describe("model catalog", () => {
  it("sorts newest first and keeps undated models last, in order", () => {
    const ids = ["mystery-a", "parakeet-tdt-0.6b-v3", "parakeet-ultra-0.6b", "mystery-b", "qwen3-asr-0.6b"];
    expect(byNewest(ids.map((id) => ({ id }))).map((m) => m.id)).toEqual([
      "parakeet-ultra-0.6b",
      "qwen3-asr-0.6b",
      "parakeet-tdt-0.6b-v3",
      "mystery-a",
      "mystery-b",
    ]);
  });

  it("gives meeting backends their shared dictation model's date", () => {
    expect(releasedOn("parakeet")).toBe(releasedOn("parakeet-tdt-0.6b-v3"));
    expect(releasedOn("qwen3")).toBe(releasedOn("qwen3-asr-0.6b"));
    expect(releasedOn("cohere2Nano")).toBe(releasedOn("cohere-transcribe-2-nano-q8"));
    expect(releasedOn("cohere2NanoANE")).toBe(releasedOn("cohere-transcribe-2-nano-ane"));
    expect(releasedOn("cohere2")).toBe(releasedOn("cohere-transcribe-2-q8"));
  });

  it("formats as month and year", () => {
    expect(formatReleased("2026-10-28")).toBe("Oct 2026");
    expect(formatReleased(null)).toBe("—");
  });

  it("maps meeting backends to the dictation weights they share", () => {
    expect(sharedWeightsOf("qwen3")).toBe("qwen3-asr-0.6b");
    expect(sharedWeightsOf("cohere2Nano")).toBe("cohere-transcribe-2-nano-q8");
    expect(sharedWeightsOf("cohere2NanoANE")).toBe("cohere-transcribe-2-nano-ane");
    expect(sharedWeightsOf("cohere2")).toBe("cohere-transcribe-2-q8");
    expect(sharedWeightsOf("deepgram")).toBeNull();
    expect(meetingBackendOf("qwen3-asr-0.6b")).toBe("qwen3");
    expect(meetingBackendOf("cohere-transcribe-2-nano-q8")).toBe("cohere2Nano");
    expect(meetingBackendOf("cohere-transcribe-2-nano-ane")).toBe("cohere2NanoANE");
    expect(meetingBackendOf("cohere-transcribe-2-q8")).toBe("cohere2");
    expect(meetingBackendOf("bark-3.0-clean")).toBeNull();
  });

  it("maps catalog dictation and meeting ids to typed speech backends", () => {
    expect(speechBackendOf("parakeet-tdt-0.6b-v3")).toBe("parakeet");
    expect(speechBackendOf("parakeet")).toBe("parakeet");
    expect(speechBackendOf("nemotron-streaming-en-1120")).toBe("nemotron");
    expect(speechBackendOf("qwen3-asr-0.6b")).toBe("qwen3");
    expect(speechBackendOf("cohere")).toBe("cohere");
    expect(speechBackendOf("cohere-transcribe-2-nano-q8")).toBe("cohere");
    expect(speechBackendOf("cohere-transcribe-2-nano-ane")).toBe("cohere");
    expect(speechBackendOf("cohere-transcribe-2-q8")).toBe("cohere");
    expect(releasedOn("cohere-transcribe-2-nano-ane")).toBe("2026-12-08");
    expect(speechBackendOf("cohere2Nano")).toBe("cohere");
    expect(speechBackendOf("cohere2NanoANE")).toBe("cohere");
    expect(speechBackendOf("cohere2")).toBe("cohere");
    expect(speechBackendOf("bark-3.0-clean")).toBe("bark");
    expect(speechBackendOf("unknown-id")).toBeNull();
  });

  it("parses grouped MB, decimal GB, comma GB, and built-in size labels", () => {
    expect(parseSizeLabelMB("~600 MB")).toBe(600);
    expect(parseSizeLabelMB("1,300 MB")).toBe(1300);
    expect(parseSizeLabelMB("~1.3 GB")).toBe(1300);
    expect(parseSizeLabelMB("1,3 GB")).toBe(1300);
    expect(parseSizeLabelMB("Built-in")).toBe(0);
    expect(parseSizeLabelMB("")).toBe(0);
  });

  it("deduplicates shared-weights downloads across both residency directions", () => {
    expect(
      combinedDownloadMB(
        { id: "parakeet-tdt-0.6b-v3", sizeLabel: "~600 MB", isDownloaded: false },
        { id: "parakeet", sizeLabel: "~600 MB", isDownloaded: false },
      ),
    ).toBe(600);
    expect(
      combinedDownloadMB(
        { id: "parakeet-tdt-0.6b-v3", sizeLabel: "~600 MB", isDownloaded: true },
        { id: "parakeet", sizeLabel: "~600 MB", isDownloaded: false },
      ),
    ).toBe(0);
    expect(
      combinedDownloadMB(
        { id: "parakeet-tdt-0.6b-v3", sizeLabel: "~600 MB", isDownloaded: false },
        { id: "parakeet", sizeLabel: "~600 MB", isDownloaded: true },
      ),
    ).toBe(0);
    expect(
      combinedDownloadMB(
        { id: "parakeet-tdt-0.6b-v3", sizeLabel: "Built-in", isDownloaded: false },
        { id: "parakeet", sizeLabel: "~600 MB", isDownloaded: false },
      ),
    ).toBe(600);
    expect(
      combinedDownloadMB(
        { id: "parakeet-unified-en-1120", sizeLabel: "~600 MB", isDownloaded: false },
        { id: "qwen3", sizeLabel: "~1.2 GB", isDownloaded: false },
      ),
    ).toBe(1800);
    expect(
      combinedDownloadMB(
        { id: "cohere-transcribe-2-q8", sizeLabel: "~2.4 GB", isDownloaded: true },
        { id: "cohere2", sizeLabel: "~2.4 GB", isDownloaded: false },
      ),
    ).toBe(0);
    expect(
      combinedDownloadMB(
        { id: "cohere-transcribe-2-nano-ane", sizeLabel: "~585 MB", isDownloaded: true },
        { id: "cohere2NanoANE", sizeLabel: "~585 MB", isDownloaded: false },
      ),
    ).toBe(0);
  });
});
