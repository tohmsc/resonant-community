import { describe, expect, it } from "vitest";
import { byNewest, formatReleased, releasedOn, sharedWeightsOf } from "../modelCatalog";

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
  });

  it("formats as month and year", () => {
    expect(formatReleased("2026-10-28")).toBe("Oct 2026");
    expect(formatReleased(null)).toBe("—");
  });

  it("maps meeting backends to the dictation weights they share", () => {
    expect(sharedWeightsOf("qwen3")).toBe("qwen3-asr-0.6b");
    expect(sharedWeightsOf("deepgram")).toBeNull();
  });
});
