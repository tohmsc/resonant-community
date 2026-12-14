import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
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

import { dictationAction, DictationModelRow, MeetingModelRow, ModelRow, type ModelsApi } from "../screens/SettingsModels";
import { CatalogRow, languageNames, resolveRecommendedSetupStep, SlotRow } from "../screens/SpeechModels";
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
      expect(winLabsHtml).toContain('aria-label="Additional indicators"');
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

describe("Supported languages on catalog, setup and model rows", () => {
  const EU25 = ["bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk"];
  const v3 = sampleDictationModel({ id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", maker: "nvidia", isActive: true, supportedLanguages: EU25, supportedLanguageCount: 25 });
  let host: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);
  });

  afterEach(() => {
    act(() => root.unmount());
    host.remove();
    Reflect.deleteProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  });

  const mount = (el: ReturnType<typeof createElement>) => act(() => root.render(el));
  const toggle = (selector: string) => {
    const btn = host.querySelector(selector);
    if (!(btn instanceof HTMLButtonElement)) throw new Error(`no button ${selector}`);
    act(() => btn.click());
    return btn;
  };
  const chips = () =>
    [...host.querySelectorAll(".lang-chips li")].map((li) => ({
      label: li.firstChild?.textContent ?? "",
      on: li.classList.contains("on"),
    }));
  const srCue = (index: number) => host.querySelectorAll(".lang-chips li")[index]?.querySelector(".sr-only")?.textContent ?? "";

  it("CatalogRow fills every primed language (English and Dutch on Auto) and lists them first", () => {
    mount(createElement("ul", null, createElement(CatalogRow, {
      m: v3, lang: "auto", primedLanguages: ["en", "nl"], best: false, action: null, progress: null,
    })));
    expect(host.querySelector(".lang-chips")).toBeNull();
    const btn = toggle(".cat-langs-btn");
    expect(btn.getAttribute("aria-expanded")).toBe("true");
    expect(btn.getAttribute("aria-controls")).toBe("cat-langs-parakeet-tdt-0.6b-v3");
    expect(host.querySelector("#cat-langs-parakeet-tdt-0\\.6b-v3")?.classList.contains("cat-langs")).toBe(true);
    const list = chips();
    expect(list).toHaveLength(25);
    expect(list.slice(0, 2)).toEqual([{ label: "English", on: true }, { label: "Dutch", on: true }]);
    expect(srCue(0)).toContain("your dictation language");
    expect(srCue(1)).toContain("your dictation language");
    expect(srCue(2)).toBe("");
    expect(list.filter((c) => c.on)).toHaveLength(2);
    toggle(".cat-langs-btn");
    expect(host.querySelector(".lang-chips")).toBeNull();
    expect(host.innerHTML).not.toMatch(/[✨★✦⭐]/);
  });

  it("languageNames sorts every target first, then A–Z", () => {
    expect(languageNames(v3, ["nl", "en"]).slice(0, 3)).toEqual(["Dutch", "English", "Bulgarian"]);
    expect(languageNames(v3, [])[0]).toBe("Bulgarian");
  });

  it("SlotRow unfolds the active model's languages, yours filled", () => {
    mount(createElement(SlotRow, {
      kind: "Dictation", model: v3, isBest: false, meta: "25 languages · ~2 GB · Ready", progress: null,
      switcher: createElement("span", null, "Switch"), targets: ["nl", "en"],
    }));
    const btn = host.querySelector(".sm-slot-meta .cat-langs-btn");
    expect(btn?.textContent).toBe("Languages");
    expect(btn?.getAttribute("aria-expanded")).toBe("false");
    expect(btn?.getAttribute("data-tip")).toBe("Show the 25 languages Parakeet v3 understands");
    toggle(".sm-slot-meta .cat-langs-btn");
    expect(host.querySelector(".sm-slot-langs")?.id).toBe("sm-slot-langs-dictation-parakeet-tdt-0.6b-v3");
    expect(chips().slice(0, 2)).toEqual([{ label: "Dutch", on: true }, { label: "English", on: true }]);
    expect(host.innerHTML).not.toMatch(/[✨★✦⭐]/);
  });

  it("SlotRow stays plain for one language, no model, or no targets prop", () => {
    mount(createElement(SlotRow, {
      kind: "Meetings", model: sampleDictationModel({ supportedLanguages: ["en"] }), isBest: false, meta: "English · ~2 GB",
      progress: null, switcher: null,
    }));
    expect(host.querySelector(".cat-langs-btn")).toBeNull();
    mount(createElement(SlotRow, { kind: "Meetings", model: null, isBest: false, meta: "Pick a model.", progress: null, switcher: null }));
    expect(host.querySelector(".cat-langs-btn")).toBeNull();
    // Without targets, chips open with nothing filled.
    mount(createElement(SlotRow, { kind: "Dictation", model: v3, isBest: false, meta: "", progress: null, switcher: null }));
    toggle(".cat-langs-btn");
    expect(chips().some((c) => c.on)).toBe(false);
  });

  it("ModelRow turns coverage into a disclosure only when it gets more than one language", () => {
    const base = { name: "Parakeet v3", description: "Best accuracy", size: "~500 MB", action: null, coverage: "25 languages" };
    const plain = renderToStaticMarkup(createElement(ModelRow, base));
    expect(plain).toContain('<span class="mdl-cov">25 languages</span>');
    expect(plain).not.toContain("mdl-cov-btn");

    mount(createElement("ul", null, createElement(ModelRow, { ...base, supportedLanguages: EU25, targets: ["nl"] })));
    expect(host.querySelector(".mdl-langs")).toBeNull();
    const btn = toggle(".mdl-cov-btn");
    expect(btn.getAttribute("aria-expanded")).toBe("true");
    const strip = host.querySelector(".mdl-langs");
    expect(strip?.id).toBe(btn.getAttribute("aria-controls"));
    expect(chips()[0]).toEqual({ label: "Dutch", on: true });

    mount(createElement("ul", null, createElement(ModelRow, { ...base, coverage: "English only", supportedLanguages: ["en"] })));
    expect(host.querySelector(".mdl-cov-btn")).toBeNull();
  });

  it("DictationModelRow and MeetingModelRow pass the model's languages through", () => {
    const api: ModelsApi = { models: sampleModelsSnapshot(), error: null, pending: null, run: async () => true, reload: () => {} };
    mount(createElement("ul", null, createElement(DictationModelRow, { m: v3, api, targets: ["en"] })));
    toggle(".mdl-cov-btn");
    expect(chips()[0]).toEqual({ label: "English", on: true });
    mount(createElement("ul", null, createElement(MeetingModelRow, {
      m: sampleMeetingModel({ supportedLanguages: EU25 }), api, targets: ["de"],
    })));
    toggle(".mdl-cov-btn");
    expect(chips()[0]).toEqual({ label: "German", on: true });
  });
});
