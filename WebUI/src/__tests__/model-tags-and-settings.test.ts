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

import { ModelRow } from "../screens/SettingsModels";
import { CatalogRow, SlotRow } from "../screens/SpeechModels";
import { SettingsScreen } from "../screens/Settings";
import type { DictationModel } from "../bridge";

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

  it("hides the live field streaming toggle on Windows while keeping it on macOS", () => {
    const macHtml = renderToStaticMarkup(
      createElement(SettingsScreen, {
        page: "dictation",
        onOpenImport: () => {},
      }),
    );
    expect(macHtml).toContain("Type live into the text field (Beta)");
    expect(macHtml).toContain("Clear glass pill (Beta)");

    document.documentElement.classList.add("platform-win");
    try {
      const winHtml = renderToStaticMarkup(
        createElement(SettingsScreen, {
          page: "dictation",
          onOpenImport: () => {},
        }),
      );
      expect(winHtml).not.toContain("Type live into the text field (Beta)");
      expect(winHtml).not.toContain("Clear glass pill (Beta)");
    } finally {
      document.documentElement.classList.remove("platform-win");
    }
  });
});
