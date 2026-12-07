// @vitest-environment jsdom
import { createElement } from "react";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { AIStatus, AskRecipe, MeetingDetail } from "../bridge";
import { AIActivityBanner, AIStatusPill } from "../components/AIStatusPill";
import { AskTemplatesManager } from "../components/AskTemplatesManager";
import { AIProcessingScreen } from "../screens/AIProcessing";
import { MeetingDetailScreen } from "../screens/MeetingDetail";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const __dirname = dirname(fileURLToPath(import.meta.url));
const WEBUI_SRC = resolve(__dirname, "..");

let root: Root;
let host: HTMLDivElement;
let calls: { method: string; params: unknown }[];
let recipesState: AskRecipe[];
let aiState: AIStatus;
let detailState: MeetingDetail;

function makeAIStatus(over: Partial<AIStatus> = {}): AIStatus {
  return {
    mode: "auto",
    dictationCleanupEnabled: true,
    useCLIInAuto: true,
    resolvedDictation: {
      engineId: "apple",
      label: "Apple Intelligence (On-device)",
      detail: "Runs natively on macOS.",
    },
    resolvedMeetings: {
      engineId: "cli",
      label: "Claude Code (Subscription)",
      detail: "Uses your signed-in local Claude Code in isolated single-turn mode.",
    },
    appleIntelligence: { available: true },
    byok: {
      provider: "gemini",
      model: "gemini-2.5-flash",
      defaultModel: "gemini-2.5-flash",
      baseUrl: "",
      hasKey: false,
      keyHint: null,
    },
    localAI: {
      preset: "ollama",
      endpointUrl: "http://127.0.0.1:11434/v1",
      model: "llama3.2",
      hasKey: false,
      reachable: false,
      detectedModels: [],
    },
    cli: {
      preferred: "auto",
      detected: [
        { id: "claude", name: "Claude Code", path: "/usr/local/bin/claude" },
        { id: "codex", name: "Codex CLI", path: "/usr/local/bin/codex" },
        { id: "gemini", name: "Gemini CLI", path: "/usr/local/bin/gemini" },
      ],
    },
    ...over,
  };
}

beforeEach(() => {
  calls = [];
  aiState = makeAIStatus();
  recipesState = [
    { id: "whatDidIMiss", title: "Quick Recap", prompt: "Summarize what was discussed.", isBuiltIn: true },
    { id: "summarizeKeyDecisions", title: "Key Decisions", prompt: "List decisions reached.", isBuiltIn: true },
    { id: "extractActionItems", title: "Action Items", prompt: "List concrete action items.", isBuiltIn: true },
    { id: "objectionsAndRisks", title: "Risks & Blockers", prompt: "List concerns and risks.", isBuiltIn: true },
  ];
  detailState = {
    id: "m1",
    title: "Architecture Review",
    startedAt: "2026-12-03T10:00:00Z",
    endedAt: "2026-12-03T10:30:00Z",
    scheduledStart: null,
    scheduledEnd: null,
    durationSeconds: 1800,
    wordCount: 420,
    appName: "Zoom",
    conferencingURL: null,
    organizer: "Sara",
    people: [{ name: "Sara", email: "sara@example.com" }],
    calendarName: "Work",
    summary: "Agreed on rollout.",
    enhancedNotes: "## Decisions\n- Ship Gemini BYOK and Ask templates.",
    userNotes: null,
    postMeetingNotes: null,
    actionItems: [],
    bookmarks: [],
    transcript: "**Sara** (0:10)\nLet's wire Gemini and custom templates.",
    hasRefinedTranscript: false,
    hasAudio: false,
    folderId: null,
    enhancedNotesEngine: "Claude Code (Subscription)",
    isEnhancingNotes: false,
  };

  window.webkit = {
    messageHandlers: {
      resonant: {
        postMessage: vi.fn(async (msg: { method: string; params: unknown }) => {
          calls.push(msg);
          switch (msg.method) {
            case "ai.status":
              return JSON.stringify(aiState);
            case "ai.update": {
              const p = (msg.params ?? {}) as Record<string, unknown>;
              if (typeof p.mode === "string") {
                aiState = { ...aiState, mode: p.mode as AIStatus["mode"] };
              }
              if (typeof p.byokProvider === "string") {
                aiState = {
                  ...aiState,
                  byok: { ...aiState.byok, provider: p.byokProvider as AIStatus["byok"]["provider"] },
                };
              }
              if (typeof p.preferredCLI === "string") {
                aiState = {
                  ...aiState,
                  cli: { ...aiState.cli, preferred: p.preferredCLI as AIStatus["cli"]["preferred"] },
                };
              }
              return JSON.stringify(aiState);
            }
            case "meetings.recipes":
              return JSON.stringify(recipesState);
            case "meetings.saveRecipe": {
              const p = msg.params as { id?: string; title: string; prompt: string };
              const idx = p.id ? recipesState.findIndex((r) => r.id === p.id && !r.isBuiltIn) : -1;
              if (idx >= 0) {
                recipesState[idx] = { ...recipesState[idx]!, title: p.title, prompt: p.prompt };
              } else {
                recipesState = [...recipesState, { id: `ask_custom_${recipesState.length + 1}`, title: p.title, prompt: p.prompt, isBuiltIn: false }];
              }
              return JSON.stringify(recipesState);
            }
            case "meetings.deleteRecipe": {
              const p = msg.params as { id: string };
              recipesState = recipesState.filter((r) => r.id !== p.id || r.isBuiltIn);
              return JSON.stringify(recipesState);
            }
            case "meetings.detail":
              return JSON.stringify(detailState);
            case "templates.list":
              return JSON.stringify([]);
            default:
              return JSON.stringify({ ok: true });
          }
        }),
      },
    },
  };

  host = document.createElement("div");
  document.body.appendChild(host);
  root = createRoot(host);
});

afterEach(() => {
  act(() => root.unmount());
  host.remove();
  delete window.webkit;
  vi.restoreAllMocks();
});

const flush = () => act(async () => {
  await new Promise((r) => setTimeout(r, 0));
});

describe("AI awareness, Gemini/multi-CLI config, and customizable Ask templates", () => {
  it("exposes Google Gemini BYOK and Claude Code / Codex / Gemini CLIs on AIProcessingScreen", async () => {
    aiState = makeAIStatus({
      byok: { ...aiState.byok, provider: "anthropic" },
    });
    const onChanged = vi.fn();
    window.addEventListener("resonant:ai-changed", onChanged);
    try {
      await act(async () => {
        root.render(createElement(AIProcessingScreen, { onOpenMCP: () => {} }));
      });
      await flush();

      expect(host.textContent).toContain("Claude Code");
      expect(host.textContent).toContain("Codex CLI");
      expect(host.textContent).toContain("Gemini CLI");

      // Expand BYOK disclosure and select Google Gemini
      const byokToggle = Array.from(host.querySelectorAll("button.aip-sec-h"))
        .find((b) => b.textContent?.includes("Your own API key")) as HTMLButtonElement;
      expect(byokToggle).toBeDefined();
      await act(async () => { byokToggle.click(); });
      await flush();

      const geminiBtn = Array.from(host.querySelectorAll("button.aip-prov"))
        .find((b) => b.textContent?.includes("Gemini")) as HTMLButtonElement;
      expect(geminiBtn).toBeDefined();
      await act(async () => { geminiBtn.click(); });
      await flush();

      expect(calls.some((c) => c.method === "ai.update" && (c.params as Record<string, unknown>).byokProvider === "gemini")).toBe(true);
      expect(onChanged).toHaveBeenCalled();
    } finally {
      window.removeEventListener("resonant:ai-changed", onChanged);
    }
  });

  it("switches AI modes via AIStatusPill and avoids ai.status in readOnly floating mode", async () => {
    await act(async () => {
      root.render(createElement(AIStatusPill, { compact: true, onOpenSettings: () => {} }));
    });
    await flush();

    const trigger = host.querySelector("button.ai-pill") as HTMLButtonElement;
    expect(trigger.textContent).toContain("Claude Code");
    await act(async () => { trigger.click(); });
    await flush();

    const offlineOpt = Array.from(host.querySelectorAll("button.ai-pop-opt"))
      .find((b) => b.textContent?.includes("Built-in offline")) as HTMLButtonElement;
    expect(offlineOpt).toBeDefined();
    await act(async () => { offlineOpt.click(); });
    await flush();
    expect(calls.some((c) => c.method === "ai.update" && (c.params as Record<string, unknown>).mode === "offline")).toBe(true);

    // Floating readOnly pill must never call ai.status on restricted surfaces.
    calls = [];
    await act(async () => {
      root.render(createElement(AIStatusPill, {
        compact: true,
        readOnly: true,
        overrideEngineId: "cli",
        overrideLabel: "Gemini CLI (Subscription)",
      }));
    });
    await flush();
    expect(calls.some((c) => c.method === "ai.status")).toBe(false);
    expect(host.querySelector("button.ai-pill")?.textContent).toContain("Gemini CLI");
  });

  it("supports Ask template creation, starter presets, deletion, and protects built-ins", async () => {
    let latest = [...recipesState];
    await act(async () => {
      root.render(createElement(AskTemplatesManager, {
        recipes: latest,
        onRecipesChange: (next) => { latest = next; },
      }));
    });
    await flush();

    // Built-in templates have no Delete button.
    expect(host.querySelector('button[aria-label="Delete Quick Recap"]')).toBeNull();

    // One-click starter preset saves a customizable template.
    const execPreset = Array.from(host.querySelectorAll("button.md-ask-chip"))
      .find((b) => b.textContent?.includes("Executive Brief")) as HTMLButtonElement;
    expect(execPreset).toBeDefined();
    await act(async () => { execPreset.click(); });
    await flush();

    expect(calls.some((c) => c.method === "meetings.saveRecipe")).toBe(true);
    expect(latest.some((r) => r.title === "Executive Brief" && !r.isBuiltIn)).toBe(true);

    await act(async () => {
      root.render(createElement(AskTemplatesManager, {
        recipes: latest,
        onRecipesChange: (next) => { latest = next; },
      }));
    });
    await flush();

    const delBtn = host.querySelector('button[aria-label="Delete Executive Brief"]') as HTMLButtonElement;
    expect(delBtn).not.toBeNull();
    await act(async () => { delBtn.click(); });
    await flush();
    expect(calls.some((c) => c.method === "meetings.deleteRecipe")).toBe(true);
    expect(latest.some((r) => r.title === "Executive Brief")).toBe(false);
  });

  it("hides summary provenance and renders live AIActivityBanner + minified floating pill dock on MeetingDetailScreen", async () => {
    detailState = { ...detailState, isEnhancingNotes: true };
    await act(async () => {
      root.render(createElement(MeetingDetailScreen, {
        id: "m1",
        item: undefined,
        folders: [],
        backLabel: "Home",
        onBack: () => {},
        onOpenPerson: () => {},
        onNewFolder: () => {},
        onEditTags: () => {},
        onDelete: () => {},
      }));
    });
    await flush();

    expect(host.textContent).not.toContain("Generated with");
    expect(host.textContent).toContain("Enhancing meeting notes");
    expect(host.querySelector(".md-ask-head")).toBeNull();
    expect(host.querySelector(".md-float-pill")).not.toBeNull();

    // Render live activity banner standalone with phases and fallback warning
    await act(async () => {
      root.render(createElement(AIActivityBanner, {
        active: true,
        title: "Writing up meeting notes",
        engineId: "apple",
        engineLabel: "Apple Intelligence (On-device)",
        phases: [{ title: "Summarizing", state: "active" }],
        onSwitchEngine: () => {},
      }));
    });
    expect(host.textContent).toContain("Apple Intelligence");
    expect(host.textContent).toContain("Switch AI");
  });

  it("renders AIStatusPill safely when ai.status returns a partial or empty payload", async () => {
    aiState = {} as AIStatus;
    await act(async () => {
      root.render(createElement(AIStatusPill, { task: "meetings", onOpenSettings: () => {} }));
    });
    await flush();

    const trigger = host.querySelector("button.ai-pill") as HTMLButtonElement;
    expect(trigger).not.toBeNull();
    expect(trigger.textContent).toContain("Built-in offline");

    await act(async () => { trigger.click(); });
    await flush();
    expect(host.querySelector(".ai-pop")?.textContent).toContain("Subscription CLI");
  });

  it("keeps zero sparkle or star icons across AI & template components", () => {
    for (const rel of [
      "components/AIStatusPill.tsx",
      "components/AskTemplatesManager.tsx",
      "screens/AIProcessing.tsx",
    ]) {
      const src = readFileSync(resolve(WEBUI_SRC, rel), "utf8");
      expect(src).not.toMatch(/sparkle|[✨★✦⭐]/i);
    }
  });
});
