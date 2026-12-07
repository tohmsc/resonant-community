// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { AIStatus, AskAnswer, AskRecipe, FeedItem, MeetingDetail, MeetingTemplateDTO } from "../bridge";
import { Icons } from "../components/Icons";
import { buildItemMenuSpec } from "../components/Organize";
import { Markdown, MeetingDetailScreen } from "../screens/MeetingDetail";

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

function makeFeedItem(over: Partial<FeedItem> = {}): FeedItem {
  return {
    id: "m1",
    kind: "meeting",
    text: "Weekly Architecture Sync",
    date: "2026-12-03T10:00:00Z",
    appName: "Zoom",
    bundleId: null,
    url: null,
    title: "Weekly Architecture Sync",
    durationSeconds: 1800,
    wordCount: 540,
    hasTranscript: true,
    tags: ["roadmap"],
    folderIds: [],
    companyIds: [],
    people: [
      { name: "Sarah Chen", email: "sarah@acme.com" },
      { name: "Alex Rivera", email: "alex@acme.com" },
    ],
    ...over,
  };
}

function makeDetail(over: Partial<MeetingDetail> = {}): MeetingDetail {
  return {
    id: "m1",
    title: "Weekly Architecture Sync",
    startedAt: "2026-12-03T10:00:00Z",
    endedAt: "2026-12-03T10:30:00Z",
    scheduledStart: null,
    scheduledEnd: null,
    durationSeconds: 1800,
    wordCount: 540,
    appName: "Zoom",
    conferencingURL: null,
    organizer: "Sarah Chen",
    people: [
      { name: "Sarah Chen", email: "sarah@acme.com" },
      { name: "Alex Rivera", email: "alex@acme.com" },
    ],
    calendarName: "Work",
    summary: "Quick high-level summary of the architecture review.",
    enhancedNotes: [
      "## Overview",
      "",
      "Finalized rollout scope and staffing [0:15].",
      "",
      "## Decisions",
      "",
      "- **Database sharding:** Proceed with tenant keys (0:42)",
      "  - Keep dual-writes active during cutover [1:05]",
      "- **API Gateway** — Roll out rate limits next week",
    ].join("\n"),
    userNotes: null,
    postMeetingNotes: null,
    actionItems: [],
    bookmarks: [],
    transcript: [
      "**Speaker 1** (0:15) <!-- speaker:participant:1 -->",
      "Let us walk through the rollout plan first.",
      "",
      "**Alex Rivera** (0:42) <!-- speaker:participant:2 -->",
      "Tenant keys work well for database sharding.",
      "",
      "**Speaker 3** (1:05) <!-- speaker:participant:3 -->",
      "We will keep dual-writes active until Friday.",
    ].join("\n"),
    hasRefinedTranscript: false,
    hasAudio: false,
    folderId: null,
    speakerAliases: { "participant:2": "Alex Rivera" },
    speakerStatuses: [
      {
        speakerKey: "participant:1",
        state: "suggested",
        displayName: "Sarah Chen",
        email: "sarah@acme.com",
        confidence: 0.78,
        voiceKnown: true,
        reason: "Voice match",
      },
      {
        speakerKey: "participant:2",
        state: "confirmed",
        displayName: "Alex Rivera",
        email: "alex@acme.com",
        confidence: 0.94,
        voiceKnown: true,
        reason: "Voice remembered",
      },
      {
        speakerKey: "participant:3",
        state: "unknown",
        displayName: null,
        email: null,
        confidence: null,
        voiceKnown: false,
        reason: null,
      },
    ],
    voiceIdEnabled: true,
    meetingTagsEnabled: false,
    appleNotesSynced: false,
    enhancedNotesEngine: "Claude Code (Subscription)",
    isEnhancingNotes: false,
    canContinue: true,
    ...over,
  };
}

describe("MeetingDetail redesign", () => {
  let root: Root;
  let host: HTMLDivElement;
  let calls: { method: string; params: Record<string, unknown> }[];
  let detailState: MeetingDetail;
  let recipesState: AskRecipe[];
  let templatesState: MeetingTemplateDTO[];

  beforeEach(() => {
    calls = [];
    detailState = makeDetail();
    recipesState = [
      { id: "whatDidIMiss", title: "Quick Recap", isBuiltIn: true },
      { id: "summarizeKeyDecisions", title: "Key Decisions", isBuiltIn: true },
    ];
    templatesState = [
      { id: "standup", name: "Daily Standup", summary: "Short updates", iconName: "list.bullet", isBuiltIn: true, sections: [] },
      { id: "exec", name: "Executive Brief", summary: "Top-level outcomes", iconName: "doc.text", isBuiltIn: false, sections: [] },
    ];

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
              case "meetings.regenerateNotes":
                detailState = { ...detailState, templateId: (p.templateId as string | null) ?? null };
                return JSON.stringify(detailState);
              case "meetings.renameSpeaker": {
                const key = p.speakerKey as string;
                const label = p.label as string;
                detailState = {
                  ...detailState,
                  speakerAliases: { ...detailState.speakerAliases, [key]: label },
                  speakerStatuses: (detailState.speakerStatuses ?? []).map((st) =>
                    st.speakerKey === key
                      ? { ...st, state: "confirmed", displayName: label, voiceKnown: true, reason: "Voice remembered" }
                      : st,
                  ),
                };
                return JSON.stringify(detailState);
              }
              case "meetings.ask": {
                const answer: AskAnswer = {
                  question: (p.question as string) || "Quick Recap",
                  answer: "Sharding uses tenant keys [0:42].",
                  citations: [{ speaker: "Alex Rivera", seconds: 42, excerpt: "Tenant keys work well." }],
                  engine: "Claude Code (Subscription)",
                };
                return JSON.stringify(answer);
              }
              case "appleNotes.syncMeeting":
                return JSON.stringify({ ok: true });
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

  it("Markdown renders headings, ordered/nested lists, bold lead-ins, lede, valid clickable timestamps, and rejects invalid seconds", () => {
    const stamps: number[] = [];
    const md = [
      "## Overview",
      "",
      "Aligned on launch [0:42].",
      "",
      "### Details",
      "",
      "- **Database sharding:** Proceed with tenant keys [1:05–1:20]",
      "  - Dual writes remain active (2:15)",
      "1. First milestone",
      "2. Invalid time [1:99] and (1:75)",
    ].join("\n");

    act(() => {
      root.render(createElement(Markdown, { text: md, onStamp: (s) => stamps.push(s) }));
    });

    expect(host.querySelector("h2.md-h2")?.textContent).toBe("Overview");
    expect(host.querySelector("p.md-lede")).not.toBeNull();
    expect(host.querySelector("h3.md-h3")?.textContent).toBe("Details");
    expect(host.querySelector("li > ul")).not.toBeNull();
    expect(host.querySelector("ol")).not.toBeNull();
    expect(host.querySelector(".md-lead")?.textContent).toBe("Database sharding:");

    const buttons = Array.from(host.querySelectorAll<HTMLButtonElement>("button.md-stamp"));
    expect(buttons.map((b) => b.textContent)).toEqual(["0:42", "1:05–1:20", "2:15"]);

    act(() => {
      for (const b of buttons) b.click();
    });
    expect(stamps).toEqual([42, 65, 135]);
    expect(host.textContent).toContain("[1:99]");
    expect(host.textContent).toContain("(1:75)");

    // ledeFirst applies .md-lede to an opening summary paragraph without ## Overview
    act(() => {
      root.render(createElement(Markdown, { text: "Standalone summary paragraph.", ledeFirst: true }));
    });
    expect(host.querySelector("p.md-lede")?.textContent).toBe("Standalone summary paragraph.");
  });

  it("gates header tags behind meetingTagsEnabled and never renders inline suggested #tag ghost chips", async () => {
    const item = makeFeedItem({ tags: ["roadmap", "q4"] });

    act(() => {
      root.render(createElement(MeetingDetailScreen, {
        id: "m1",
        item,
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

    // Off by default: no #tag chips, no Tags trigger, and zero suggested ghost chips.
    expect(host.querySelector(".md-tag")).toBeNull();
    expect(host.querySelector('[aria-label="Tags and folders"]')).toBeNull();
    expect(host.querySelector(".md-chip.ghost")).toBeNull();

    // Enabled via Labs: shows #tag chips & compact icon trigger, still zero inline suggested chips.
    detailState = makeDetail({
      meetingTagsEnabled: true,
      title: "Engineering roadmap & architecture sprint",
    });
    act(() => {
      root.render(createElement(MeetingDetailScreen, {
        key: "tags-on",
        id: "m1",
        item,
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

    expect(Array.from(host.querySelectorAll(".md-tag-open")).map((e) => e.textContent)).toEqual(["#roadmap", "#q4"]);
    expect(host.querySelector('[aria-label="Tags and folders"]')).not.toBeNull();
    expect(host.querySelector(".md-chip.ghost")).toBeNull();
  });

  it("renders unified 28px split Regenerate button, zero summary provenance, suppresses duplicate Summary, and jumps to Transcript on stamp click", async () => {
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

    expect(host.querySelector(".set-select")).toBeNull();
    expect(host.querySelector(".md-note-attr")).toBeNull();
    expect(host.textContent).not.toContain("Generated with");
    expect(host.textContent).not.toContain("Claude Code (Subscription)");
    // Duplicate Summary section is suppressed because enhancedNotes starts with ## Overview
    expect(host.textContent).not.toContain("Quick high-level summary");

    const splitMain = host.querySelector<HTMLButtonElement>(".md-split-main");
    expect(splitMain?.textContent).toContain("Regenerate");
    act(() => { splitMain!.click(); });
    await flush();
    expect(calls.some((c) => c.method === "meetings.regenerateNotes")).toBe(true);

    // Choose template from split menu
    const chev = host.querySelector<HTMLButtonElement>('[aria-label="Choose note template"]');
    expect(chev).not.toBeNull();
    await act(async () => { chev!.click(); });
    await flush();
    const standupOption = Array.from(document.querySelectorAll<HTMLElement>(".menu .mi"))
      .find((el) => el.textContent?.includes("Daily Standup"));
    expect(standupOption).toBeDefined();
    await act(async () => { standupOption!.click(); });
    await flush();
    expect(calls.some((c) => c.method === "meetings.regenerateNotes" && c.params.templateId === "standup")).toBe(true);

    // Click timestamp chip in enhancedNotes -> jumps to Transcript tab
    const noteStamp = host.querySelector<HTMLButtonElement>(".md-panel button.md-stamp");
    expect(noteStamp).not.toBeNull();
    await act(async () => { noteStamp!.click(); });
    await flush();
    expect(host.querySelector('[role="tab"][aria-selected="true"]')?.textContent).toContain("Transcript");
  });

  it("renders calm ghost Continue button (no red dot) and moves Apple Notes into the ⋯ menu", async () => {
    const item = makeFeedItem();
    const onDelete = vi.fn();

    act(() => {
      root.render(createElement(MeetingDetailScreen, {
        id: "m1",
        item,
        folders: [],
        backLabel: "Home",
        onBack: () => {},
        onOpenPerson: () => {},
        onNewFolder: () => {},
        onEditTags: () => {},
        onDelete,
      }));
    });
    await flush();
    await flush();

    const continueBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent?.trim() === "Continue");
    expect(continueBtn).toBeDefined();
    expect(continueBtn?.classList.contains("btn")).toBe(true);
    expect(continueBtn?.classList.contains("g")).toBe(true);
    expect(continueBtn?.querySelector(".mp-dot")).toBeNull();

    // Apple Notes should NOT be a standalone top-bar icon button
    expect(host.querySelector('.md-acts button.md-ia[aria-label*="Apple Notes"]')).toBeNull();

    // Verify Apple Notes and monochrome icons exist in the ⋯ MenuSpec (and open the menu)
    const spec = buildItemMenuSpec(item, [], {
      showTags: false,
      appleNotes: { synced: false, onSelect: () => {} },
      onNewFolder: () => {},
      onEditTags: () => {},
      onDelete,
    });
    expect(spec.entries.some((e) => e.type === "item" && e.label === "Back up to Apple Notes")).toBe(true);
    expect(spec.entries.some((e) => e.type === "item" && e.label === "Tags…")).toBe(false);

    const moreTrigger = host.querySelector<HTMLButtonElement>('.md-acts button[aria-label="Organize"]');
    expect(moreTrigger).not.toBeNull();
    await act(async () => { moreTrigger!.click(); });
    await flush();
    expect(document.body.textContent).toContain("Back up to Apple Notes");
  });

  it("renders minified 40px Floating Pill dock, supports / Prompts, and unfolds replies on click/hover/focus", async () => {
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

    const pill = host.querySelector<HTMLElement>(".md-float-pill");
    expect(pill).not.toBeNull();
    expect(pill?.querySelector(".md-compose")).not.toBeNull();
    expect(pill?.querySelector(".md-pill-replies")).toBeNull();

    // Open Prompts menu via / button and run a recipe
    const slashBtn = pill!.querySelector<HTMLButtonElement>('button[aria-label="Prompts"]');
    expect(slashBtn).not.toBeNull();
    await act(async () => { slashBtn!.click(); });
    await flush();

    const recapItem = Array.from(pill!.querySelectorAll<HTMLButtonElement>(".md-prompts-item"))
      .find((b) => b.textContent?.includes("Quick Recap"));
    expect(recapItem).toBeDefined();
    await act(async () => { recapItem!.click(); });
    await flush();

    expect(calls.some((c) => c.method === "meetings.ask" && c.params.recipe === "whatDidIMiss")).toBe(true);
    expect(pill!.querySelector(".md-chat-thread")).not.toBeNull();
    // Answer footer no longer renders a duplicate .md-engine badge
    expect(pill!.querySelector(".md-ans-f .md-engine")).toBeNull();

    // Collapse drawer -> pill folds back to single 40px bar with '1 reply' trigger
    const hideBtn = pill!.querySelector<HTMLButtonElement>('button[aria-label="Hide replies"]');
    expect(hideBtn).not.toBeNull();
    await act(async () => { hideBtn!.click(); });
    expect(pill!.querySelector(".md-chat-thread")).toBeNull();

    const repliesChip = pill!.querySelector<HTMLButtonElement>(".md-pill-replies");
    expect(repliesChip?.textContent).toContain("1 reply");

    // 1. Click unfolds, click again folds
    await act(async () => { repliesChip!.click(); });
    expect(pill!.querySelector(".md-chat-thread")).not.toBeNull();
    await act(async () => { pill!.querySelector<HTMLButtonElement>(".md-pill-replies")!.click(); });
    expect(pill!.querySelector(".md-chat-thread")).toBeNull();

    // 2. Hover unfolds, mouseleave folds
    await act(async () => {
      pill!.querySelector(".md-pill-replies")!.dispatchEvent(new MouseEvent("mouseover", { bubbles: true }));
    });
    expect(pill!.querySelector(".md-chat-thread")).not.toBeNull();
    await act(async () => {
      pill!.dispatchEvent(new MouseEvent("mouseout", { bubbles: true }));
    });
    expect(pill!.querySelector(".md-chat-thread")).toBeNull();

    // 3. Focusing follow-up input unfolds, Escape folds
    const followUpInput = pill!.querySelector<HTMLInputElement>(".md-compose input")!;
    expect(followUpInput.placeholder).toBe("Ask a follow-up…");
    await act(async () => { followUpInput.focus(); });
    expect(pill!.querySelector(".md-chat-thread")).not.toBeNull();
    await act(async () => {
      followUpInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    });
    expect(pill!.querySelector(".md-chat-thread")).toBeNull();
  });

  it("shows speaker hover card in Transcript bar and confirms voiceprint on one-click Confirm", async () => {
    const onOpenSettings = vi.fn();

    act(() => {
      root.render(createElement(MeetingDetailScreen, {
        id: "m1",
        item: makeFeedItem(),
        folders: [],
        initialTab: "transcript",
        backLabel: "Home",
        onBack: () => {},
        onOpenPerson: () => {},
        onNewFolder: () => {},
        onEditTags: () => {},
        onDelete: () => {},
        onOpenSettings,
      }));
    });
    await flush();
    await flush();

    const suggChip = host.querySelector<HTMLButtonElement>(".md-spk-chip.is-suggested");
    expect(suggChip).not.toBeNull();
    expect(suggChip?.textContent).toContain("Sarah Chen?");

    await act(async () => {
      suggChip!.dispatchEvent(new MouseEvent("mouseover", { bubbles: true }));
    });

    const card = host.querySelector<HTMLElement>(".md-spk-card");
    expect(card).not.toBeNull();
    expect(card?.textContent).toContain("Sarah Chen");
    expect(card?.textContent).toContain("sarah@acme.com");
    expect(card?.textContent).toContain("Voice match · 78%");

    const confirmBtn = Array.from(card!.querySelectorAll<HTMLButtonElement>("button"))
      .find((b) => b.textContent?.includes("Confirm"));
    expect(confirmBtn).toBeDefined();

    await act(async () => { confirmBtn!.click(); });
    await flush();

    expect(calls.some((c) =>
      c.method === "meetings.renameSpeaker" &&
      c.params.id === "m1" &&
      c.params.speakerKey === "participant:1" &&
      c.params.label === "Sarah Chen" &&
      c.params.confirmVoice === true,
    )).toBe(true);

    const vidBtn = host.querySelector<HTMLButtonElement>(".md-vid-btn");
    expect(vidBtn?.textContent).toBe("Voice ID on");
    act(() => { vidBtn!.click(); });
    expect(onOpenSettings).toHaveBeenCalledTimes(1);
    expect(Object.keys(Icons)).not.toHaveLength(0);
  });
});
