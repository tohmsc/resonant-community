import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

vi.mock("../bridge", async () => {
  const actual = await vi.importActual<typeof import("../bridge")>("../bridge");
  return {
    ...actual,
    call: vi.fn().mockResolvedValue({}),
    on: vi.fn().mockReturnValue(() => {}),
  };
});

import { dictationAction, ModelRow, type ModelsApi } from "../screens/SettingsModels";
import { CatalogRow, resolveRecommendedSetupStep, SlotRow } from "../screens/SpeechModels";
import { SettingsScreen } from "../screens/Settings";
import type { DictationModel, MeetingModel, ModelsSnapshot } from "../bridge";

const __dirname = dirname(fileURLToPath(import.meta.url));
const WEBUI_SRC = resolve(__dirname, "..");

const sampleDictationModel = (over: Partial<DictationModel> = {}): DictationModel => ({
  id: "cohere-transcribe-q8",
  displayName: "Cohere Transcribe (Beta)",
  description: "High accuracy offline model",
  sizeBytes: 2_000_000_000,
  sizeLabel: "~2 GB",
  isActive: false,
  isDownloaded: true,
  isLoaded: false,
  isDownloading: false,
  downloadProgress: 1,
  supportedLanguageCount: 14,
  supportsAutoLanguage: true,
  maker: "cohere",
  supportedLanguages: ["en", "de"],
  ...over,
});

describe("Model state pill tags (Best fit / Beta / mismatch)", () => {
  it("applies distinct state classes on ModelRow, SlotRow, and CatalogRow with no sparkle/star icons", () => {
    const modelRowHtml = renderToStaticMarkup(
      createElement(ModelRow, {
        name: "Cohere Transcribe",
        recommended: true,
        active: true,
        tags: ["Beta"],
        description: "High accuracy",
        size: "~2 GB",
        action: createElement("span", null, "In use"),
      }),
    );
    expect(modelRowHtml).toContain("mdl-tag rec best is-active");
    expect(modelRowHtml).toContain("mdl-tag beta");

    const catalogHtml = renderToStaticMarkup(
      createElement(CatalogRow, {
        m: sampleDictationModel({ isActive: true, supportedLanguages: ["en"] }),
        lang: "ja",
        best: true,
        action: createElement("span", null, "In use"),
        progress: null,
      }),
    );
    expect(catalogHtml).toContain("mdl-tag best is-active");
    expect(catalogHtml).toContain("mdl-tag beta");
    expect(catalogHtml).toContain("mdl-tag mismatch");

    const slotHtml = renderToStaticMarkup(
      createElement(SlotRow, {
        kind: "Dictation",
        model: sampleDictationModel({ isActive: true }),
        isBest: true,
        meta: "14 languages · ~2 GB",
        progress: null,
        switcher: createElement("span", null, "Switch"),
      }),
    );
    expect(slotHtml).toContain("mdl-tag best is-active");
    expect(slotHtml).toContain("mdl-tag beta");

    for (const html of [modelRowHtml, catalogHtml, slotHtml]) {
      expect(html).not.toMatch(/[✨★✦⭐]/);
    }

    const stylesCss = readFileSync(resolve(WEBUI_SRC, "styles.css"), "utf8");
    const screensCss = readFileSync(resolve(WEBUI_SRC, "screens.css"), "utf8");
    expect(stylesCss).toContain("--tag-best-bg");
    expect(stylesCss).toContain("--tag-beta-bg");
    expect(screensCss).toContain(".mdl-tag.best");
    expect(screensCss).toContain(".mdl-tag.beta");
    expect(screensCss).toContain(".mdl-tag.mismatch");
  });

  it("places Pause media while recording under Meetings (not Dictation) and keeps Duck system audio under Dictation", () => {
    const dictationHtml = renderToStaticMarkup(
      createElement(SettingsScreen, {
        page: "dictation",
        onOpenImport: () => {},
      }),
    );
    expect(dictationHtml).toContain("Duck system audio");
    expect(dictationHtml).not.toContain("Pause media while recording");

    const meetingsHtml = renderToStaticMarkup(
      createElement(SettingsScreen, {
        page: "meetings",
        onOpenImport: () => {},
      }),
    );
    expect(meetingsHtml).toContain("Pause media while recording");
    expect(meetingsHtml).toContain("meeting starts");
  });

  it("keeps beta flags in General › Advanced › Labs on macOS and hides macOS-only beta toggles on Windows", () => {
    const macDictationHtml = renderToStaticMarkup(createElement(SettingsScreen, { page: "dictation", onOpenImport: () => {} }));
    // No circular "Open Labs" link from Dictation any more; the flags live in one place.
    expect(macDictationHtml).not.toContain("Open Labs");
    expect(macDictationHtml).not.toContain('aria-label="Type live into the text field"');
    expect(macDictationHtml).not.toContain('aria-label="Clear glass pill"');

    // The older "labs" id opens General, whose Advanced section holds Labs.
    const macLabsHtml = renderToStaticMarkup(createElement(SettingsScreen, { page: "labs", onOpenImport: () => {} }));
    const adv = macLabsHtml.indexOf('class="sl-adv"');
    expect(adv).toBeGreaterThan(0);
    expect(macLabsHtml.indexOf('id="sec-labs"')).toBeGreaterThan(adv);
    expect(macLabsHtml).toContain('aria-label="Additional indicators"');
    expect(macLabsHtml).toContain('aria-label="Clear glass pill"');
    expect(macLabsHtml).toContain('aria-label="Type live into the text field"');
    expect(macLabsHtml).toContain("Labs telemetry");

    document.documentElement.classList.add("platform-win");
    try {
      const winDictationHtml = renderToStaticMarkup(createElement(SettingsScreen, { page: "dictation", onOpenImport: () => {} }));
      expect(winDictationHtml).not.toContain("Open Labs");
      expect(winDictationHtml).not.toContain('aria-label="Type live into the text field"');
      expect(winDictationHtml).not.toContain('aria-label="Clear glass pill"');

      const winLabsHtml = renderToStaticMarkup(createElement(SettingsScreen, { page: "labs", onOpenImport: () => {} }));
      expect(winLabsHtml).not.toContain('aria-label="Additional indicators"');
      expect(winLabsHtml).not.toContain('aria-label="Clear glass pill"');
      expect(winLabsHtml).not.toContain('aria-label="Type live into the text field"');
      expect(winLabsHtml).toContain('aria-label="Smart meeting auto-stop"');
    } finally {
      document.documentElement.classList.remove("platform-win");
    }
  });
});

const sampleMeetingModel = (over: Partial<MeetingModel> = {}): MeetingModel => ({
  id: "parakeet",
  displayName: "Parakeet",
  description: "Fast CPU meeting model",
  sizeLabel: "~600 MB",
  isActive: false,
  isDefault: true,
  isDownloaded: false,
  isDownloading: false,
  downloadProgress: 0,
  sharesMemory: true,
  ...over,
});

const sampleModelsSnapshot = (over: Partial<ModelsSnapshot> = {}): ModelsSnapshot => ({
  activeDictationModelId: "cohere-transcribe-2-nano-q8",
  isDictationBusy: false,
  dictation: [sampleDictationModel({ id: "cohere-transcribe-2-nano-q8", isActive: true, isDownloaded: false })],
  activeMeetingBackendId: "parakeet",
  isMeetingRecording: false,
  isMeetingDownloading: false,
  meeting: [sampleMeetingModel()],
  speakers: [],
  ...over,
});

describe("Recommended setup recovery & loading labels", () => {
  it("resolves every dictation and meeting transition without getting stuck in Setting up", () => {
    const idleState = { dictSawBusy: false, meetSawBusy: false, sent: null };

    // Active download marks dict busy.
    expect(resolveRecommendedSetupStep(
      { dict: "cohere-transcribe-2-nano-q8", meet: "parakeet" },
      sampleModelsSnapshot({
        isDictationBusy: true,
        dictation: [sampleDictationModel({ id: "cohere-transcribe-2-nano-q8", isActive: true, isDownloaded: false, isDownloading: true, downloadProgress: 0.4 })],
      }),
      idleState,
    )).toEqual({ kind: "markDictBusy" });

    // Downloaded-but-still-loading also marks dict busy.
    expect(resolveRecommendedSetupStep(
      { dict: "cohere-transcribe-2-nano-q8", meet: "parakeet" },
      sampleModelsSnapshot({
        isDictationBusy: false,
        dictation: [sampleDictationModel({ id: "cohere-transcribe-2-nano-q8", isActive: true, isDownloaded: true, isDownloading: true, downloadProgress: 1 })],
      }),
      idleState,
    )).toEqual({ kind: "markDictBusy" });

    // Downloaded, active, and idle advances to meeting step.
    expect(resolveRecommendedSetupStep(
      { dict: "cohere-transcribe-2-nano-q8", meet: "parakeet" },
      sampleModelsSnapshot({
        dictation: [sampleDictationModel({ id: "cohere-transcribe-2-nano-q8", isActive: true, isDownloaded: true, isDownloading: false })],
      }),
      { dictSawBusy: true, meetSawBusy: false, sent: null },
    )).toEqual({ kind: "advanceToMeeting" });

    // Externally switched away clears setup.
    expect(resolveRecommendedSetupStep(
      { dict: "cohere-transcribe-2-nano-q8", meet: "parakeet" },
      sampleModelsSnapshot({
        dictation: [sampleDictationModel({ id: "cohere-transcribe-2-nano-q8", isActive: false, isDownloaded: false })],
      }),
      idleState,
    )).toEqual({ kind: "clear" });

    // Cancelled download without an error after seeing busy clears setup.
    expect(resolveRecommendedSetupStep(
      { dict: "cohere-transcribe-2-nano-q8", meet: "parakeet" },
      sampleModelsSnapshot({
        dictation: [sampleDictationModel({ id: "cohere-transcribe-2-nano-q8", isActive: true, isDownloaded: false, isDownloading: false, error: null })],
      }),
      { dictSawBusy: true, meetSawBusy: false, sent: null },
    )).toEqual({ kind: "clear" });

    // Meeting needing download triggers models.downloadMeeting.
    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: false, isDownloading: false, isActive: false })],
      }),
      idleState,
    )).toEqual({ kind: "runMeeting", method: "models.downloadMeeting", id: "parakeet", step: "download:parakeet" });

    // Already-sent select step that failed to activate clears setup instead of hanging.
    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: true, isDownloading: false, isActive: false })],
      }),
      { dictSawBusy: true, meetSawBusy: false, sent: "select:parakeet" },
    )).toEqual({ kind: "clear" });

    // Aborted meeting download without error after seeing busy clears setup.
    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: false, isDownloading: false, isActive: false, error: null })],
      }),
      { dictSawBusy: true, meetSawBusy: true, sent: "download:parakeet" },
    )).toEqual({ kind: "clear" });

    // Downloaded meeting waits cleanly while a meeting recording is in progress.
    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        isMeetingRecording: true,
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: true, isDownloading: false, isActive: false })],
      }),
      idleState,
    )).toEqual({ kind: "wait" });

    // Unrelated dictation transfer waits instead of prematurely setting dictSawBusy.
    expect(resolveRecommendedSetupStep(
      { dict: "cohere-transcribe-2-nano-q8", meet: "parakeet" },
      sampleModelsSnapshot({
        isDictationBusy: true,
        dictation: [sampleDictationModel({ id: "cohere-transcribe-2-nano-q8", isActive: true, isDownloaded: false, isDownloading: false })],
      }),
      idleState,
    )).toEqual({ kind: "wait" });

    // Unrelated meeting transfer waits, then runMeeting fires once idle, and its immediate idle reply waits instead of clearing.
    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        isMeetingDownloading: true,
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: false, isDownloading: false, isActive: false })],
      }),
      idleState,
    )).toEqual({ kind: "wait" });

    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        isMeetingDownloading: false,
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: false, isDownloading: false, isActive: false })],
      }),
      { dictSawBusy: true, meetSawBusy: false, sent: "download:parakeet" },
    )).toEqual({ kind: "wait" });

    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        isMeetingDownloading: true,
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: false, isDownloading: true, isActive: false })],
      }),
      { dictSawBusy: true, meetSawBusy: false, sent: "download:parakeet" },
    )).toEqual({ kind: "markMeetBusy" });

    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        isMeetingDownloading: false,
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: true, isDownloading: false, isActive: false })],
      }),
      { dictSawBusy: true, meetSawBusy: true, sent: "download:parakeet" },
    )).toEqual({ kind: "runMeeting", method: "models.selectMeeting", id: "parakeet", step: "select:parakeet" });

    expect(resolveRecommendedSetupStep(
      { dict: null, meet: "parakeet" },
      sampleModelsSnapshot({
        isMeetingDownloading: false,
        meeting: [sampleMeetingModel({ id: "parakeet", isDownloaded: true, isDownloading: false, isActive: true })],
      }),
      { dictSawBusy: true, meetSawBusy: false, sent: "select:parakeet" },
    )).toEqual({ kind: "clear" });
  });

  it("renders Loading… instead of 100% while a downloaded dictation model is still loading", () => {
    const api: ModelsApi = {
      models: sampleModelsSnapshot(),
      error: null,
      pending: null,
      run: async () => true,
      reload: () => {},
    };
    const loadingHtml = renderToStaticMarkup(
      createElement("div", null, dictationAction(
        sampleDictationModel({ isDownloaded: true, isDownloading: true, downloadProgress: 1 }),
        api,
      )),
    );
    expect(loadingHtml).toContain("Loading…");
    expect(loadingHtml).not.toContain("100%");

    const downloadingHtml = renderToStaticMarkup(
      createElement("div", null, dictationAction(
        sampleDictationModel({ isDownloaded: false, isDownloading: true, downloadProgress: 0.42 }),
        api,
      )),
    );
    expect(downloadingHtml).toContain("42%");
    expect(downloadingHtml).not.toContain("Loading…");
  });
});
