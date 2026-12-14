// @vitest-environment jsdom
import { createElement } from "react";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { FeedItem, MeetingDetail, MeetingsToday } from "../bridge";
import { MeetingController } from "../components/MeetingController";
import { MeetingPanel } from "../components/MeetingPanel";
import { buildItemMenuSpec } from "../components/Organize";
import { MeetingsProvider } from "../meetings";
import { Companion } from "../screens/Companion";
import { MeetingDetailScreen } from "../screens/MeetingDetail";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

let root: Root;
let host: HTMLDivElement;
let calls: { method: string; params: unknown }[];
let todayState: MeetingsToday;
let detailState: MeetingDetail;
let failContinueMessage: string | null = null;

const flush = async () => {
  await act(async () => {
    await new Promise((r) => setTimeout(r, 0));
  });
};

beforeEach(() => {
  calls = [];
  failContinueMessage = null;
  document.documentElement.classList.remove("platform-win");
  window.history.replaceState(null, "", "/");
  todayState = {
    calendarAccess: true,
    events: [],
    live: null,
    recentContinuable: null,
  };
  detailState = {
    id: "m1",
    title: "Product Sync",
    startedAt: "2026-12-03T10:00:00Z",
    endedAt: "2026-12-03T10:30:00Z",
    scheduledStart: null,
    scheduledEnd: null,
    durationSeconds: 1800,
    wordCount: 320,
    appName: "Zoom",
    conferencingURL: null,
    organizer: "Sara",
    people: [{ name: "Sara", email: "sara@example.com" }],
    calendarName: "Work",
    summary: "Agreed on next steps.",
    enhancedNotes: "## Decisions\n- Ship seamless continue.",
    userNotes: null,
    postMeetingNotes: null,
    actionItems: [],
    bookmarks: [],
    transcript: "**Sara** (0:10)\nLet's continue this later.",
    hasRefinedTranscript: false,
    hasAudio: true,
    folderId: null,
    enhancedNotesEngine: "Apple Intelligence",
    isEnhancingNotes: false,
    canContinue: true,
  };

  window.webkit = {
    messageHandlers: {
      resonant: {
        postMessage: vi.fn(async (msg: { method: string; params: unknown }) => {
          calls.push(msg);
          switch (msg.method) {
            case "meetings.today":
              return JSON.stringify(todayState);
            case "meetings.continue":
              if (failContinueMessage) {
                throw new Error(failContinueMessage);
              }
              return JSON.stringify({
                ...todayState,
                live: {
                  phase: "recording",
                  title: "Product Sync",
                  appName: "Zoom",
                  startedAt: "2026-12-03T10:00:00Z",
                  meetingId: (msg.params as { meetingId?: string })?.meetingId ?? "m1",
                },
              });
            case "meetings.record":
            case "meetings.joinAndRecord":
              return JSON.stringify({
                ...todayState,
                live: {
                  phase: "recording",
                  title: "New Meeting",
                  appName: "Zoom",
                  startedAt: "2026-12-03T10:35:00Z",
                },
              });
            case "meetings.dismiss":
              return JSON.stringify({ ...todayState, live: null });
            case "meetings.detail":
              return JSON.stringify(detailState);
            case "templates.list":
              return JSON.stringify([]);
            case "meetings.recipes":
              return JSON.stringify([]);
            case "ai.status":
              return JSON.stringify({
                mode: "auto",
                dictationCleanupEnabled: true,
                useCLIInAuto: false,
                resolvedDictation: { engineId: "apple", label: "Apple Intelligence", detail: "" },
                resolvedMeetings: { engineId: "apple", label: "Apple Intelligence", detail: "" },
                appleIntelligence: { available: true },
                byok: { provider: "gemini", model: "gemini-2.5-flash", defaultModel: "gemini-2.5-flash", baseUrl: "", hasKey: false, keyHint: null },
                localAI: { preset: "ollama", endpointUrl: "http://127.0.0.1:11434/v1", model: "llama3.2", hasKey: false, reachable: false, detectedModels: [] },
                cli: { preferred: "auto", detected: [] },
              });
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
  document.documentElement.classList.remove("platform-win");
  window.history.replaceState(null, "", "/");
  vi.restoreAllMocks();
});

const dummyItem: FeedItem = {
  id: "m1",
  kind: "meeting",
  title: "Product Sync",
  text: "",
  date: "2026-12-03T10:00:00Z",
  appName: "Zoom",
  bundleId: null,
  url: null,
  durationSeconds: 1800,
  wordCount: 320,
  folderIds: [],
  tags: [],
  people: [],
  hasTranscript: true,
};

describe("Continue meeting recording UI", () => {
  it("renders Continue button on standalone MeetingDetailScreen and triggers meetings.continue", async () => {
    act(() => {
      root.render(
        createElement(MeetingDetailScreen, {
          id: "m1",
          item: dummyItem,
          folders: [],
          backLabel: "Home",
          onBack: () => {},
          onOpenPerson: () => {},
          onNewFolder: () => {},
          onEditTags: () => {},
          onDelete: () => {},
        })
      );
    });
    await flush();
    await flush();

    const continueBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Continue");
    expect(continueBtn).toBeTruthy();

    act(() => {
      continueBtn!.click();
    });
    await flush();

    expect(calls.some((c) => c.method === "meetings.continue" && (c.params as { meetingId: string }).meetingId === "m1")).toBe(true);
  });

  it("renders Continue and Start new in MeetingPanel for detecting rejoin, saved phase, and idle recentContinuable", async () => {
    // 1. Detecting rejoin phase
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "detecting",
        title: "Product Sync",
        appName: "Zoom",
        startedAt: null,
        continuingMeetingId: "m-rejoin-1",
        continuingMeetingTitle: "Product Sync",
      },
    };
    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(MeetingPanel, { onClose: () => {} })));
    });
    await flush();

    expect(host.textContent).toContain("Rejoined");
    const buttons = [...host.querySelectorAll("button")];
    const contBtn = buttons.find((b) => b.textContent?.trim() === "Continue");
    const newBtn = buttons.find((b) => b.textContent?.trim() === "Start new");
    expect(contBtn).toBeTruthy();
    expect(newBtn).toBeTruthy();

    act(() => {
      newBtn!.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.record" && (c.params as { forceNew?: boolean }).forceNew === true)).toBe(true);
  });

  it("renders Continue bar for saved and idle recentContinuable states in MeetingPanel", async () => {
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "saved",
        title: "Product Sync",
        appName: "Zoom",
        startedAt: null,
        savedMeetingId: "m-saved-1",
      },
    };
    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(MeetingPanel, { onClose: () => {} })));
    });
    await flush();

    const savedContBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Continue");
    expect(savedContBtn).toBeTruthy();

    act(() => root.unmount());
    root = createRoot(host);

    calls = [];
    todayState = {
      calendarAccess: true,
      events: [],
      live: null,
      recentContinuable: {
        id: "m-interrupted-2",
        title: "Architecture Deep Dive",
        endedAt: new Date().toISOString(),
        interrupted: true,
      },
    };
    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(MeetingPanel, { onClose: () => {} })));
    });
    await flush();

    expect(host.textContent).toContain("Interrupted:");
    expect(host.textContent).toContain("Architecture Deep Dive");
    const idleContBtn = [...host.querySelectorAll(".mp-continue-bar button")][0] as HTMLButtonElement | undefined;
    expect(idleContBtn?.textContent?.trim()).toBe("Continue");
    act(() => {
      idleContBtn!.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.continue" && (c.params as { meetingId: string }).meetingId === "m-interrupted-2")).toBe(true);
  });

  it("renders Continue for a previously recorded live calendar event in MeetingController", async () => {
    const nowMs = Date.now();
    todayState = {
      calendarAccess: true,
      events: [
        {
          id: "cal-ev-1",
          title: "Design Sync",
          start: new Date(nowMs - 5 * 60_000).toISOString(),
          end: new Date(nowMs + 25 * 60_000).toISOString(),
          url: "https://meet.google.com/abc-defg-hij",
          attendees: 3,
          recordedMeetingId: "m-cal-saved",
        },
      ],
      live: null,
      recentContinuable: null,
    };

    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(MeetingController)));
    });
    await flush();

    const contBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Continue");
    expect(contBtn).toBeTruthy();

    act(() => {
      contBtn!.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.continue" && (c.params as { meetingId: string }).meetingId === "m-cal-saved")).toBe(true);
  });

  it("renders Companion DetectCard Continue/Start new and hides Companion on saved phase", async () => {
    window.history.replaceState(null, "", "?mode=detect");
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "detecting",
        title: "Design Review",
        appName: "Zoom",
        startedAt: null,
        continuingMeetingId: "m-detect-1",
        continuingMeetingTitle: "Design Review",
      },
      recentContinuable: null,
    };
    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    expect(host.textContent).toContain("Design Review");
    expect(host.textContent).toContain("Rejoined");
    expect(host.textContent).toContain("Zoom");
    const contBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Continue");
    const newBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Start new");
    expect(contBtn).toBeTruthy();
    expect(newBtn).toBeTruthy();

    act(() => {
      contBtn!.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.continue" && (c.params as { meetingId: string }).meetingId === "m-detect-1")).toBe(true);

    // Remount DetectCard cleanly in detecting state and verify Start new passes forceNew: true.
    act(() => root.unmount());
    root = createRoot(host);
    calls = [];
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "detecting",
        title: "Design Review",
        appName: "Zoom",
        startedAt: null,
        continuingMeetingId: "m-detect-1",
        continuingMeetingTitle: "Design Review",
      },
      recentContinuable: null,
    };
    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    const freshNewBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Start new");
    expect(freshNewBtn).toBeTruthy();
    act(() => {
      freshNewBtn!.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.record" && (c.params as { forceNew?: boolean }).forceNew === true)).toBe(true);

    // Push saved phase: floating Companion hides immediately (filing & continuation move to main app).
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "saved",
        title: "Saved Call",
        appName: "Zoom",
        startedAt: null,
        savedMeetingId: "m-dock-saved",
      },
      recentContinuable: null,
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();

    expect(host.querySelector(".companion-root")).toBeNull();
  });

  it("includes Continue Recording in Organize menu on both macOS and Windows", () => {
    const macSpec = buildItemMenuSpec(dummyItem, [], {
      onContinueMeeting: () => {},
      onNewFolder: () => {},
      onEditTags: () => {},
    });
    expect(macSpec.entries.some((entry) => entry.type === "item" && entry.label === "Continue Recording")).toBe(true);

    document.documentElement.classList.add("platform-win");
    const winSpec = buildItemMenuSpec(dummyItem, [], {
      onContinueMeeting: () => {},
      onNewFolder: () => {},
      onEditTags: () => {},
    });
    expect(winSpec.entries.some((entry) => entry.type === "item" && entry.label === "Continue Recording")).toBe(true);
  });

  it("renders Continue buttons across Detail, Panel, and Controller on Windows", async () => {
    document.documentElement.classList.add("platform-win");
    todayState = {
      calendarAccess: true,
      events: [
        {
          id: "cal-win-1",
          title: "Design Sync",
          start: new Date(Date.now() - 5 * 60_000).toISOString(),
          end: new Date(Date.now() + 25 * 60_000).toISOString(),
          url: null,
          attendees: 2,
          recordedMeetingId: "m-win-1",
        },
      ],
      live: {
        phase: "saved",
        title: "Design Sync",
        appName: "Zoom",
        startedAt: null,
        savedMeetingId: "m-win-1",
      },
      recentContinuable: {
        id: "m-win-1",
        title: "Design Sync",
        endedAt: new Date().toISOString(),
        interrupted: true,
      },
    };

    act(() => {
      root.render(
        createElement(
          MeetingsProvider,
          null,
          createElement(MeetingController),
          createElement(MeetingPanel, { onClose: () => {} }),
          createElement(MeetingDetailScreen, {
            id: "m1",
            item: dummyItem,
            folders: [],
            backLabel: "Home",
            onBack: () => {},
            onOpenPerson: () => {},
            onNewFolder: () => {},
            onEditTags: () => {},
            onDelete: () => {},
          })
        )
      );
    });
    await flush();
    await flush();

    const continueButtons = [...host.querySelectorAll("button")].filter((b) => b.textContent?.trim() === "Continue");
    expect(continueButtons.length).toBeGreaterThanOrEqual(3);
  });

  it("shows role=alert error without unhandled rejection across MeetingPanel, MeetingController, and MeetingDetailScreen", async () => {
    failContinueMessage = "Could not continue this meeting recording.";
    const rejections: unknown[] = [];
    const onRejected = (reason: unknown) => { rejections.push(reason); };
    process.on("unhandledRejection", onRejected);

    try {
      todayState = {
        calendarAccess: true,
        events: [],
        live: null,
        recentContinuable: {
          id: "m-fail-1",
          title: "Broken Meeting",
          endedAt: new Date().toISOString(),
          interrupted: true,
        },
      };
      act(() => {
        root.render(createElement(MeetingsProvider, null, createElement(MeetingPanel, { onClose: () => {} })));
      });
      await flush();

      const contBtn = [...host.querySelectorAll(".mp-continue-bar button")][0] as HTMLButtonElement | undefined;
      expect(contBtn).toBeTruthy();
      act(() => {
        contBtn!.click();
      });
      await flush();
      await flush();

      expect([...host.querySelectorAll('[role="alert"]')].some((el) => el.textContent?.includes("Could not continue this meeting recording."))).toBe(true);

      act(() => root.unmount());
      root = createRoot(host);
      todayState = {
        calendarAccess: true,
        events: [
          {
            id: "cal-fail-1",
            title: "Design Sync",
            start: new Date(Date.now() - 5 * 60_000).toISOString(),
            end: new Date(Date.now() + 25 * 60_000).toISOString(),
            url: null,
            attendees: 2,
            recordedMeetingId: "m-fail-2",
          },
        ],
        live: null,
        recentContinuable: null,
      };
      act(() => {
        root.render(createElement(MeetingsProvider, null, createElement(MeetingController)));
      });
      await flush();

      const mcContBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Continue");
      expect(mcContBtn).toBeTruthy();
      act(() => {
        mcContBtn!.click();
      });
      await flush();
      await flush();
      expect([...host.querySelectorAll('[role="alert"]')].some((el) => el.textContent?.includes("Could not continue this meeting recording."))).toBe(true);

      act(() => root.unmount());
      root = createRoot(host);
      todayState = { calendarAccess: true, events: [], live: null, recentContinuable: null };
      act(() => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(MeetingDetailScreen, {
              id: "m1",
              item: dummyItem,
              folders: [],
              backLabel: "Home",
              onBack: () => {},
              onOpenPerson: () => {},
              onNewFolder: () => {},
              onEditTags: () => {},
              onDelete: () => {},
            })
          )
        );
      });
      await flush();
      await flush();

      const detailContBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Continue");
      expect(detailContBtn).toBeTruthy();
      act(() => {
        detailContBtn!.click();
      });
      await flush();
      await flush();
      expect([...host.querySelectorAll('[role="alert"]')].some((el) => el.textContent?.includes("Could not continue this meeting recording."))).toBe(true);
      expect(rejections).toHaveLength(0);
    } finally {
      process.off("unhandledRejection", onRejected);
    }
  });

  it("shows Recording pill when meeting is active on Detail and passes forceNew on plain Record over recentContinuable", async () => {
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "recording",
        title: "Product Sync",
        appName: "Zoom",
        startedAt: "2026-12-03T10:00:00Z",
        meetingId: "m1",
      },
      recentContinuable: null,
    };
    act(() => {
      root.render(
        createElement(
          MeetingsProvider,
          null,
          createElement(MeetingDetailScreen, {
            id: "m1",
            item: dummyItem,
            folders: [],
            backLabel: "Home",
            onBack: () => {},
            onOpenPerson: () => {},
            onNewFolder: () => {},
            onEditTags: () => {},
            onDelete: () => {},
          })
        )
      );
    });
    await flush();
    await flush();

    const pill = host.querySelector(".md-rec-pill");
    expect(pill?.textContent).toContain("Recording");
    expect([...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Continue")).toBeUndefined();

    act(() => root.unmount());
    root = createRoot(host);
    calls = [];

    todayState = {
      calendarAccess: true,
      events: [],
      live: null,
      recentContinuable: {
        id: "m-int-9",
        title: "Interrupted Session",
        endedAt: new Date().toISOString(),
        interrupted: true,
      },
    };
    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(MeetingPanel, { onClose: () => {} })));
    });
    await flush();

    const recordBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Record");
    expect(recordBtn).toBeTruthy();
    act(() => {
      recordBtn!.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.record" && (c.params as { forceNew?: boolean }).forceNew === true)).toBe(true);
  });

  it("renders rejoined DetectCard with verticalized Glass Pill structure, Join + Continue, Start new, and tooltip-free Not now", async () => {
    window.history.replaceState(null, "", "?mode=detect");
    const rejoinLive = {
      phase: "detecting" as const,
      title: "Weekly Product Sync",
      appName: "Google Meet",
      startedAt: null,
      detectUrl: "https://meet.google.com/abc-defg-hij",
      continuingMeetingId: "m-rejoin-url",
      continuingMeetingTitle: "Weekly Product Sync",
    };
    todayState = {
      calendarAccess: true,
      events: [],
      live: rejoinLive,
      recentContinuable: null,
    };
    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    const head = host.querySelector(".comp-detect-head");
    const body = host.querySelector(".comp-detect-w");
    const actions = host.querySelector(".comp-detect-a");
    expect(head).not.toBeNull();
    expect(body).not.toBeNull();
    expect(actions).not.toBeNull();
    expect(head?.classList.contains("comp-cap")).toBe(true);
    expect(body?.classList.contains("comp-cap")).toBe(true);
    expect(head?.querySelector(".comp-detect-disc .comp-d-dot")).not.toBeNull();
    expect(head?.querySelector(".comp-detect-eyebrow")?.textContent).toBe("Rejoined");
    expect(body?.querySelector(".comp-detect-q")?.textContent).toBe("Weekly Product Sync");
    expect(body?.querySelector(".comp-detect-sub")?.textContent).toBe("Google Meet");
    expect(head?.contains(body!)).toBe(false);

    const closeBtn = head?.querySelector<HTMLButtonElement>('button.comp-x[aria-label="Not now"]');
    expect(closeBtn).not.toBeNull();
    expect(closeBtn?.hasAttribute("title")).toBe(false);
    expect(actions?.contains(closeBtn!)).toBe(false);

    const joinContinueBtn = actions?.querySelector<HTMLButtonElement>("button.comp-d-btn.pri");
    const startNewBtn = actions?.querySelector<HTMLButtonElement>("button.comp-d-btn.sec");
    expect(joinContinueBtn?.classList.contains("comp-cap")).toBe(true);
    expect(startNewBtn?.classList.contains("comp-cap")).toBe(true);
    expect(joinContinueBtn?.textContent?.trim()).toBe("Join + Continue");
    expect(startNewBtn?.textContent?.trim()).toBe("Start new");

    act(() => {
      joinContinueBtn!.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.joinAndRecord")).toBe(true);

    // Remount cleanly in detect state and verify Not now dismisses and closes companion.
    act(() => root.unmount());
    root = createRoot(host);
    calls = [];
    todayState = {
      calendarAccess: true,
      events: [],
      live: rejoinLive,
      recentContinuable: null,
    };
    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    const freshCloseBtn = host.querySelector<HTMLButtonElement>('button.comp-x[aria-label="Not now"]');
    expect(freshCloseBtn).not.toBeNull();
    act(() => {
      freshCloseBtn!.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.dismiss")).toBe(true);
    expect(calls.some((c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close")).toBe(true);
  });
});
