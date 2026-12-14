// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { AIStatus, AskRecipe, FeedItem, MeetingDetail, MeetingTemplateDTO } from "../bridge";
import { formatActionDue, stripDuplicateActionItemsSection } from "../meetingActionItems";
import { MeetingDetailScreen } from "../screens/MeetingDetail";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

function makeAIStatus(): AIStatus {
  return {
    mode: "auto",
    dictationCleanupEnabled: true,
    useCLIInAuto: true,
    resolvedDictation: { engineId: "cli", label: "Claude Code (Subscription)", detail: "Signed in" },
    resolvedMeetings: { engineId: "cli", label: "Claude Code (Subscription)", detail: "Signed in" },
    appleIntelligence: { available: false },
    byok: { provider: "anthropic", model: "claude-sonnet-4-5", defaultModel: "claude-sonnet-4-5", baseUrl: "", hasKey: false, keyHint: null },
    localAI: { preset: "ollama", endpointUrl: "http://127.0.0.1:11434/v1", model: "llama3.2", hasKey: false, reachable: false, detectedModels: [] },
    cli: { preferred: "auto", detected: [{ id: "claude", name: "Claude Code", path: "/usr/local/bin/claude" }] },
  };
}

function makeFeedItem(): FeedItem {
  return {
    id: "m1",
    kind: "meeting",
    text: "Pricing Sync",
    date: "2026-12-03T10:00:00Z",
    appName: "Zoom",
    bundleId: null,
    url: null,
    title: "Pricing Sync",
    durationSeconds: 900,
    wordCount: 300,
    hasTranscript: true,
    tags: [],
    folderIds: [],
    companyIds: [],
    people: [],
  };
}

function makeDetail(over: Partial<MeetingDetail> = {}): MeetingDetail {
  return {
    id: "m1",
    title: "Pricing Sync",
    startedAt: "2026-12-03T10:00:00Z",
    endedAt: "2026-12-03T10:15:00Z",
    scheduledStart: null,
    scheduledEnd: null,
    durationSeconds: 900,
    wordCount: 300,
    appName: "Zoom",
    conferencingURL: null,
    organizer: "Maya",
    people: [],
    calendarName: null,
    summary: "Aligned on pilot pricing.",
    enhancedNotes: [
      "## Pricing",
      "",
      "- **Seat price:** Agreed on $40/seat for Q1 pilot [0:15]",
      "",
      "## Next Steps",
      "",
      "- [ ] **Maya** — Send pricing sheet (due By Friday) [1:20]",
    ].join("\n"),
    userNotes: null,
    postMeetingNotes: null,
    actionItems: [
      { id: "ai-1", text: "Send pricing sheet", owner: "Maya", due: "By Friday", done: false, seconds: 80 },
    ],
    bookmarks: [],
    transcript: "**Maya** (0:15)\nAgreed on 40 dollars per seat.",
    hasRefinedTranscript: false,
    hasAudio: false,
    folderId: null,
    speakerAliases: {},
    speakerStatuses: [],
    voiceIdEnabled: true,
    meetingTagsEnabled: false,
    appleNotesSynced: false,
    enhancedNotesEngine: "Claude Code (Subscription)",
    isEnhancingNotes: false,
    canContinue: true,
    ...over,
  };
}

describe("meetingActionItems helpers", () => {
  it("strips duplicate action-item headings and checkboxes while preserving discussion sections and mixed prose", () => {
    const md = [
      "## Pricing",
      "",
      "- **Seat price:** Agreed on $40/seat [0:15]",
      "",
      "## Next Steps",
      "",
      "Coordinate launch comms across sales and support:",
      "",
      "- [ ] **Maya** — Send pricing sheet (due Friday) [1:20]",
      "- *No other action items.*",
    ].join("\n");

    const stripped = stripDuplicateActionItemsSection(md);
    expect(stripped).toContain("## Pricing");
    expect(stripped).toContain("Agreed on $40/seat");
    expect(stripped).toContain("Coordinate launch comms across sales and support:");
    expect(stripped).not.toContain("Send pricing sheet");
    expect(stripped).not.toContain("No other action items");

    const actionOnly = "## Action Items\n\n- [ ] Send deck";
    expect(stripDuplicateActionItemsSection(actionOnly)).toBe("");
  });

  it("formats due dates cleanly without redundant 'due By ...'", () => {
    expect(formatActionDue("By Friday")).toBe("due Friday");
    expect(formatActionDue("due Friday")).toBe("due Friday");
    expect(formatActionDue("EOD")).toBe("due EOD");
    expect(formatActionDue("tomorrow")).toBe("due tomorrow");
    expect(formatActionDue("")).toBeNull();
    expect(formatActionDue(null)).toBeNull();
  });
});

describe("MeetingDetailScreen action items rendering", () => {
  let root: Root;
  let host: HTMLDivElement;
  let calls: { method: string; params: Record<string, unknown> }[];
  let detailState: MeetingDetail;

  beforeEach(() => {
    calls = [];
    detailState = makeDetail();
    const recipesState: AskRecipe[] = [];
    const templatesState: MeetingTemplateDTO[] = [];

    HTMLElement.prototype.scrollTo ??= (() => {}) as typeof HTMLElement.prototype.scrollTo;
    window.matchMedia ??= (() => ({ matches: true, media: "", onchange: null, addListener: () => {}, removeListener: () => {}, addEventListener: () => {}, removeEventListener: () => {}, dispatchEvent: () => false })) as unknown as typeof window.matchMedia;

    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (msg: { method: string; params?: Record<string, unknown> }) => {
            const p = msg.params ?? {};
            calls.push({ method: msg.method, params: p });
            switch (msg.method) {
              case "ai.status":
                return JSON.stringify(makeAIStatus());
              case "templates.list":
                return JSON.stringify(templatesState);
              case "meetings.recipes":
                return JSON.stringify(recipesState);
              case "meetings.detail":
                return JSON.stringify(detailState);
              case "meetings.toggleActionItem": {
                detailState = {
                  ...detailState,
                  actionItems: detailState.actionItems.map((it) =>
                    it.id === p.actionItemId ? { ...it, done: Boolean(p.done) } : it,
                  ),
                };
                return JSON.stringify(detailState);
              }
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

  it("renders only one interactive Action items section without duplicate Markdown checkboxes and toggles cleanly", async () => {
    act(() => {
      root.render(createElement(MeetingDetailScreen, {
        id: "m1",
        item: makeFeedItem(),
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
    await flush();

    // Non-interactive markdown checkboxes and duplicate ## Next Steps heading must be stripped.
    expect(host.querySelectorAll("li.md-check").length).toBe(0);
    expect(host.textContent).toContain("Pricing");
    expect(host.textContent).not.toContain("Next Steps");

    // Interactive Action items section renders once with clean "Maya · due Friday".
    const todos = host.querySelectorAll("ul.md-todos li");
    expect(todos.length).toBe(1);
    expect(todos[0]?.textContent).toContain("Send pricing sheet");
    expect(todos[0]?.querySelector("small")?.textContent).toBe("Maya · due Friday");

    const toggleBtn = host.querySelector<HTMLButtonElement>("button.md-box-btn");
    expect(toggleBtn).not.toBeNull();
    await act(async () => {
      toggleBtn?.click();
      await Promise.resolve();
    });
    await flush();

    const toggleCall = calls.find((c) => c.method === "meetings.toggleActionItem");
    expect(toggleCall?.params).toMatchObject({ id: "m1", actionItemId: "ai-1", done: true });
    expect(host.querySelector("ul.md-todos li")?.className).toContain("done");
  });

  it("leaves enhancedNotes unmodified when actionItems is empty", async () => {
    detailState = makeDetail({
      enhancedNotes: "## Pricing\n\n- Agreed on $40/seat\n\n## Next Steps\n\n*No action items.*",
      actionItems: [],
    });

    act(() => {
      root.render(createElement(MeetingDetailScreen, {
        key: "empty-actions",
        id: "m1",
        item: makeFeedItem(),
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
    await flush();

    expect(host.querySelectorAll("ul.md-todos li").length).toBe(0);
    expect(host.textContent).toContain("Next Steps");
    expect(host.textContent).toContain("No action items.");
  });
});
