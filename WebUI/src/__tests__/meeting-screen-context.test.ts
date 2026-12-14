// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  BRIDGE_METHODS,
  type AIStatus,
  type AskRecipe,
  type FeedItem,
  type MeetingDetail,
  type MeetingScreenScene,
  type MeetingTemplateDTO,
} from "../bridge";
import { MeetingScreenTimeline } from "../components/MeetingScreenTimeline";
import { MeetingDetailScreen } from "../screens/MeetingDetail";
import { SettingsScreen } from "../screens/Settings";

Reflect.set(globalThis, "IS_REACT_ACT_ENVIRONMENT", true);

function makeScenes(): MeetingScreenScene[] {
  return [
    {
      id: "scene-1",
      startedAtSeconds: 12,
      endedAtSeconds: 48,
      dwellSeconds: 36,
      presenter: "Sara Lindqvist",
      captureSource: "remote_share",
      appName: "Zoom",
      kind: "dashboard",
      title: "Q4 Retention & Churn Dashboard",
      ocrText: "Q4 Retention 94.2%\nNet Revenue Retention $420K\nENG-412 rollout tracker\nhttps://status.example.internal/q4",
      visualSummary: "Retention trend climbed to 94.2% while $420K ARR cohort stabilized.",
      keyPoints: ["Net retention 94.2%", "Cohort revenue $420K"],
      entities: {
        urls: ["https://status.example.internal/q4"],
        filesAndTickets: ["ENG-412"],
        metrics: ["94.2%", "$420K"],
        terms: ["Retention", "Cohort"],
      },
      changeScore: 0.21,
      frameCount: 2,
      hasThumbnail: true,
    },
    {
      id: "scene-2",
      startedAtSeconds: 54,
      endedAtSeconds: 82,
      dwellSeconds: 28,
      presenter: "Alex Rivera",
      captureSource: "remote_share",
      appName: "Zoom",
      kind: "diagram",
      title: "Dual-Write Migration Flow",
      ocrText: "Client -> Gateway -> Queue -> Worker\nIdempotent consumer key",
      visualSummary: "Sequence showing queue buffering before worker commits.",
      keyPoints: ["Gateway fans writes into queue"],
      entities: {
        urls: [],
        filesAndTickets: ["migration.rs"],
        metrics: [],
        terms: ["Gateway", "Queue"],
      },
      changeScore: 0.34,
      frameCount: 1,
      hasThumbnail: false,
    },
  ];
}

function makeAIStatus(): AIStatus {
  return {
    mode: "auto",
    dictationCleanupEnabled: true,
    useCLIInAuto: true,
    resolvedDictation: { engineId: "cli", label: "Claude Code (Subscription)", detail: "Signed in" },
    resolvedMeetings: { engineId: "cli", label: "Claude Code (Subscription)", detail: "Signed in" },
    appleIntelligence: { available: false },
    byok: {
      provider: "anthropic",
      model: "claude-sonnet-4-5",
      defaultModel: "claude-sonnet-4-5",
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
    cli: { preferred: "auto", detected: [{ id: "claude", name: "Claude Code", path: "/usr/local/bin/claude" }] },
  };
}

function makeFeedItem(): FeedItem {
  return {
    id: "m-sc-1",
    kind: "meeting",
    text: "Weekly Operations Review",
    date: "2026-12-03T10:00:00Z",
    appName: "Zoom",
    bundleId: null,
    url: null,
    title: "Weekly Operations Review",
    durationSeconds: 900,
    wordCount: 120,
    hasTranscript: true,
    tags: [],
    folderIds: [],
    companyIds: [],
    people: [{ name: "Sara Lindqvist", email: "sara@example.com" }],
  };
}

function makeMeetingDetail(): MeetingDetail {
  return {
    id: "m-sc-1",
    title: "Weekly Operations Review",
    startedAt: "2026-12-03T10:00:00Z",
    endedAt: "2026-12-03T10:15:00Z",
    scheduledStart: null,
    scheduledEnd: null,
    durationSeconds: 900,
    wordCount: 120,
    appName: "Zoom",
    conferencingURL: null,
    organizer: "Sara Lindqvist",
    calendarName: "Work",
    location: null,
    isRecurring: false,
    people: [{ name: "Sara Lindqvist", email: "sara@example.com" }],
    summary: "Reviewed retention metrics and dual-write flow.",
    enhancedNotes: "## Summary\n- Retention at 94.2%\n",
    userNotes: null,
    postMeetingNotes: null,
    actionItems: [],
    bookmarks: [],
    transcript: [
      "**Sara Lindqvist** (0:14) <!-- speaker:participant:1 -->",
      "Pulling up the Q4 retention dashboard now.",
      "",
      "**Alex Rivera** (0:56) <!-- speaker:participant:2 -->",
      "Here is how the gateway forwards writes into the queue.",
    ].join("\n"),
    hasRefinedTranscript: false,
    hasAudio: false,
    folderId: null,
    speakerAliases: {},
    speakerStatuses: [],
    voiceIdEnabled: true,
    meetingTagsEnabled: false,
    appleNotesSynced: false,
    enhancedNotesEngine: "Local AI",
    isEnhancingNotes: false,
    canContinue: false,
    screenScenes: makeScenes(),
  };
}

const PNG_PIXEL = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aW00AAAAASUVORK5CYII=";

describe("Meeting screen context UI and bridge contract", () => {
  let root: Root;
  let host: HTMLDivElement;

  beforeEach(() => {
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);

    if (typeof HTMLElement.prototype.scrollTo !== "function") {
      Object.defineProperty(HTMLElement.prototype, "scrollTo", {
        configurable: true,
        writable: true,
        value: () => undefined,
      });
    }
    if (typeof window.matchMedia !== "function") {
      Object.defineProperty(window, "matchMedia", {
        configurable: true,
        writable: true,
        value: () => ({
          matches: true,
          media: "",
          onchange: null,
          addListener: () => undefined,
          removeListener: () => undefined,
          addEventListener: () => undefined,
          removeEventListener: () => undefined,
          dispatchEvent: () => false,
        }),
      });
    }

    const detail = makeMeetingDetail();
    const recipes: AskRecipe[] = [{ id: "whatDidIMiss", title: "Quick Recap", isBuiltIn: true }];
    const templates: MeetingTemplateDTO[] = [];

    Object.defineProperty(window, "webkit", {
      configurable: true,
      writable: true,
      value: {
        messageHandlers: {
          resonant: {
            postMessage: vi.fn(async (msg: { method: string; params?: Record<string, unknown> }) => {
              switch (msg.method) {
                case "ai.status":
                  return JSON.stringify(makeAIStatus());
                case "templates.list":
                  return JSON.stringify(templates);
                case "meetings.recipes":
                  return JSON.stringify(recipes);
                case "meetings.detail":
                  return JSON.stringify(detail);
                case "meetings.screenImage":
                  return JSON.stringify({ dataUrl: PNG_PIXEL });
                default:
                  return JSON.stringify({});
              }
            }),
          },
        },
      },
    });
  });

  afterEach(async () => {
    await act(async () => {
      root.unmount();
    });
    host.remove();
    vi.restoreAllMocks();
  });

  it("exposes screen context RPC methods without duplicates", () => {
    expect(BRIDGE_METHODS).toContain("meetings.captureScreenNow");
    expect(BRIDGE_METHODS).toContain("meetings.screenImage");
    expect(BRIDGE_METHODS).toContain("meetings.requestScreenPermission");
    expect(BRIDGE_METHODS).toContain("meetings.setScreenCapturePaused");
    expect(new Set(BRIDGE_METHODS).size).toBe(BRIDGE_METHODS.length);
  });

  it("renders scenes, filters by kind and query, correlates transcript, and expands OCR", async () => {
    const jumpedTo: number[] = [];
    const scenes = makeScenes();
    const turns = [
      { speaker: "Sara Lindqvist", seconds: 14, text: "Pulling up the Q4 retention dashboard now." },
      { speaker: "Alex Rivera", seconds: 56, text: "Here is how the gateway forwards writes into the queue." },
    ];

    await act(async () => {
      root.render(
        createElement(MeetingScreenTimeline, {
          meetingId: "m-sc-1",
          scenes,
          turns,
          onJumpToTranscript: (sec) => jumpedTo.push(sec),
        }),
      );
    });
    await act(async () => {
      await Promise.resolve();
    });

    expect(host.textContent).toContain("Q4 Retention & Churn Dashboard");
    expect(host.textContent).toContain("Dual-Write Migration Flow");
    expect(host.textContent).toContain("ENG-412");
    expect(host.textContent).toContain("Sara Lindqvist (0:14):");

    const thumb = host.querySelector<HTMLImageElement>("img.md-sc-thumb");
    expect(thumb?.src).toContain("data:image/png;base64,");

    const jumpBtns = Array.from(host.querySelectorAll<HTMLButtonElement>(".md-sc-head button.md-stamp"));
    const firstJump = jumpBtns[0];
    expect(firstJump).toBeDefined();
    if (firstJump) {
      await act(async () => {
        firstJump.click();
      });
    }
    expect(jumpedTo).toEqual([12]);

    const diagPill = Array.from(host.querySelectorAll<HTMLButtonElement>(".md-sc-pill")).find(
      (b) => b.textContent === "Diagrams",
    );
    expect(diagPill).toBeDefined();
    if (diagPill) {
      await act(async () => {
        diagPill.click();
      });
    }
    expect(host.textContent).not.toContain("Q4 Retention & Churn Dashboard");
    expect(host.textContent).toContain("Dual-Write Migration Flow");

    const allPill = Array.from(host.querySelectorAll<HTMLButtonElement>(".md-sc-pill")).find(
      (b) => b.textContent === "All",
    );
    if (allPill) {
      await act(async () => {
        allPill.click();
      });
    }

    const toggleOcr = host.querySelector<HTMLButtonElement>(".md-sc-ocr-toggle");
    expect(toggleOcr).not.toBeNull();
    if (toggleOcr) {
      await act(async () => {
        toggleOcr.click();
      });
    }
    expect(host.querySelector(".md-sc-ocr-pre")?.textContent).toContain("Net Revenue Retention $420K");
  });

  it("renders Screens tab and inline Transcript markers in MeetingDetailScreen", async () => {
    await act(async () => {
      root.render(
        createElement(MeetingDetailScreen, {
          id: "m-sc-1",
          item: makeFeedItem(),
          folders: [],
          backLabel: "Home",
          initialTab: "transcript",
          onBack: () => undefined,
          onOpenPerson: () => undefined,
          onNewFolder: () => undefined,
          onEditTags: () => undefined,
          onDelete: () => undefined,
        }),
      );
    });
    await act(async () => {
      await new Promise((r) => setTimeout(r, 20));
    });

    const tabsText = Array.from(host.querySelectorAll(".tabs .tab")).map((el) => el.textContent ?? "");
    expect(tabsText.some((t) => t.startsWith("Screens"))).toBe(true);

    const inlineMarkers = Array.from(host.querySelectorAll<HTMLButtonElement>(".md-turn-screen-btn"));
    expect(inlineMarkers.length).toBe(2);
    expect(inlineMarkers[0]?.textContent).toContain("Q4 Retention & Churn Dashboard");

    await act(async () => {
      inlineMarkers[1]?.click();
    });
    const activeTab = host.querySelector('.tabs .tab[aria-selected="true"]');
    expect(activeTab?.textContent).toContain("Screens");
    expect(host.querySelector(".md-sc-card.focused")?.textContent).toContain("Dual-Write Migration Flow");
  });

  it("places Screen context controls strictly inside SettingsAdvanced", () => {
    const html = renderToStaticMarkup(createElement(SettingsScreen, { page: "meetings", onOpenImport: () => undefined }));
    const advIndex = html.indexOf('class="sl-adv"');
    expect(advIndex).toBeGreaterThan(0);
    for (const label of [
      "Screen context",
      "Capture shared screen context",
      "Capture mode",
      "Others’ screen shares only",
      "Visual AI analysis",
      "Save scene thumbnails",
    ]) {
      const idx = html.indexOf(label);
      expect(idx).toBeGreaterThan(advIndex);
    }
  });
});
