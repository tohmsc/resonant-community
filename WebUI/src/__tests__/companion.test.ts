// @vitest-environment jsdom
import { createElement } from "react";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { MeetingDetail, MeetingsToday } from "../bridge";
import { MeetingsProvider } from "../meetings";
import { Companion } from "../screens/Companion";
import { MeetingDetailScreen } from "../screens/MeetingDetail";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

let root: Root;
let host: HTMLDivElement;
let calls: { method: string; params: unknown }[];
let todayState: MeetingsToday;
let detailState: MeetingDetail;

function resetURL(search: string) {
  window.history.replaceState({}, "", search);
}

beforeEach(() => {
  calls = [];
  todayState = {
    calendarAccess: true,
    events: [
      {
        id: "ev1",
        title: "Architecture Sync",
        start: new Date(Date.now() - 10 * 60_000).toISOString(),
        end: new Date(Date.now() + 20 * 60_000).toISOString(),
        url: "https://meet.google.com/abc-defg-hij",
        attendees: 3,
      },
    ],
    live: {
      phase: "recording",
      meetingId: "m1",
      title: "Architecture Sync",
      appName: "Google Meet",
      startedAt: new Date(Date.now() - 65_000).toISOString(),
      status: "Recording locally",
      micName: "MacBook Pro Microphone",
      systemAudio: true,
      paused: false,
      activeSeconds: 65,
      clockStartedAt: new Date(Date.now() - 65_000).toISOString(),
      eventId: "ev1",
      mics: [{ uid: "builtin", name: "MacBook Pro Microphone" }],
      micUid: null,
      activeMicUid: "builtin",
      aiEngineId: "cli",
      aiEngineLabel: "Claude Code (Subscription)",
    },
  };

  detailState = {
    id: "m1",
    title: "Architecture Sync",
    startedAt: new Date(Date.now() - 120_000).toISOString(),
    endedAt: new Date().toISOString(),
    scheduledStart: null,
    scheduledEnd: null,
    durationSeconds: 120,
    wordCount: 0,
    appName: "Google Meet",
    conferencingURL: null,
    organizer: "Sara",
    people: [],
    calendarName: "Work",
    summary: null,
    enhancedNotes: null,
    userNotes: null,
    postMeetingNotes: null,
    actionItems: [],
    bookmarks: [],
    transcript: "**Sara** (0:10)\nHello team",
    hasRefinedTranscript: false,
    hasAudio: false,
    folderId: null,
    enhancedNotesEngine: null,
    isEnhancingNotes: true,
  };

  window.webkit = {
    messageHandlers: {
      resonant: {
        postMessage: vi.fn(async (msg: { method: string; params: unknown }) => {
          calls.push(msg);
          switch (msg.method) {
            case "meetings.today":
            case "meetings.pause":
            case "meetings.stop":
            case "meetings.keepRecording":
              return JSON.stringify(todayState);
            case "meetings.dismiss":
              if (!(msg.params as { eventId?: string } | undefined)?.eventId) {
                todayState = { ...todayState, live: null };
              }
              return JSON.stringify(todayState);
            case "meetings.detail":
              return JSON.stringify(detailState);
            case "meetings.recipes":
            case "templates.list":
              return JSON.stringify([]);
            case "ai.status":
              return JSON.stringify({
                mode: "auto",
                resolvedMeetings: {
                  engineId: "cli",
                  label: "Claude Code (Subscription)",
                  available: true,
                  isFallback: false,
                },
                resolvedDictation: {
                  engineId: "local",
                  label: "Built-in Local Engine",
                  available: true,
                  isFallback: true,
                },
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
  delete window.webkit;
  resetURL("/");
  vi.restoreAllMocks();
});

const flush = () =>
  act(async () => {
    await new Promise((r) => setTimeout(r, 0));
  });

describe("Floating Companion redesign & Main App handoff", () => {
  it("renders minimal pill in dock mode without Ask, Notes, AI engine pill, or hover resizing", async () => {
    resetURL("/?view=companion&mode=dock");
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    expect(host.querySelector(".comp-pill")).not.toBeNull();
    expect(host.textContent).not.toContain("Claude Code");
    expect(host.querySelector('textarea[aria-label="Meeting notes"]')).toBeNull();
    expect(host.querySelector('input[aria-label="Ask about this meeting"]')).toBeNull();

    // Hovering over the pill must not send dock-open or resize calls.
    await act(async () => {
      host.querySelector(".comp-pill")?.dispatchEvent(new MouseEvent("mouseenter", { bubbles: true }));
    });
    await new Promise((r) => setTimeout(r, 150));
    expect(calls.some((c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "dock-open")).toBe(false);

    // Expanding controls opens the compact popover with Open in Resonant button.
    const controlsBtn = host.querySelector('button[aria-label="Meeting controls"]') as HTMLButtonElement;
    expect(controlsBtn).not.toBeNull();
    await act(async () => { controlsBtn.click(); });
    await flush();

    expect(host.querySelector(".comp-pop")).not.toBeNull();
    expect(host.textContent).not.toContain("Claude Code");
    expect(host.querySelector('textarea[aria-label="Meeting notes"]')).toBeNull();
    expect(host.querySelector('input[aria-label="Ask about this meeting"]')).toBeNull();

    const openMainBtn = Array.from(host.querySelectorAll("button"))
      .find((b) => b.textContent?.includes("Open in Resonant")) as HTMLButtonElement;
    expect(openMainBtn).toBeDefined();
    await act(async () => { openMainBtn.click(); });
    await flush();

    expect(calls.some((c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "open-main")).toBe(true);
  });

  it("renders inline auto-stop countdown in the fixed pill and hides immediately on processing/saved", async () => {
    resetURL("/?view=companion&mode=dock");
    todayState = {
      ...todayState,
      live: {
        ...todayState.live!,
        autoStopAt: new Date(Date.now() + 14_000).toISOString(),
      },
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    expect(host.querySelector(".comp-countdown")?.textContent).toContain("Stops in");
    expect(host.textContent).toContain("Keep");

    // Push processing phase: floating companion disappears immediately.
    todayState = {
      ...todayState,
      live: {
        phase: "processing",
        meetingId: "m1",
        title: "Architecture Sync",
        appName: "Google Meet",
        startedAt: null,
        status: "Writing up",
        processing: [{ title: "Transcribing audio", state: "active" }],
      },
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();

    expect(host.querySelector(".companion-root")).toBeNull();
  });

  it("renders live post-processing stages inline on MeetingDetailScreen and keeps Notes tab active", async () => {
    todayState = {
      ...todayState,
      live: {
        phase: "processing",
        meetingId: "m1",
        title: "Architecture Sync",
        appName: "Google Meet",
        startedAt: null,
        status: "Writing up meeting notes…",
        processing: [
          { title: "Transcribing audio", state: "complete" },
          { title: "Enhancing notes", state: "active" },
        ],
        aiEngineId: "cli",
        aiEngineLabel: "Claude Code (Subscription)",
      },
    };

    await act(async () => {
      root.render(
        createElement(
          MeetingsProvider,
          null,
          createElement(MeetingDetailScreen, {
            id: "m1",
            item: undefined,
            folders: [],
            backLabel: "Home",
            onBack: () => {},
            onOpenPerson: () => {},
            onNewFolder: () => {},
            onEditTags: () => {},
            onDelete: () => {},
          }),
        ),
      );
    });
    await flush();

    expect(host.textContent).toContain("Writing up meeting notes…");
    expect(host.textContent).toContain("Transcribing audio");
    expect(host.textContent).toContain("Enhancing notes");
    expect(host.textContent).not.toContain("No notes for this meeting yet.");
  });

  it("retries or dismisses cleanly from an error state without docking into an empty flag", async () => {
    resetURL("/?view=companion&mode=dock");
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "error",
        title: "Google Meet",
        appName: "Google Meet",
        startedAt: null,
        error: "Microphone isn't responding",
      },
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    expect(host.querySelector(".comp-detect.is-err")).not.toBeNull();
    const retryBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Retry") as HTMLButtonElement;
    expect(retryBtn).toBeDefined();
    await act(async () => { retryBtn.click(); });
    await flush();
    expect(calls.some((c) => c.method === "meetings.keepRecording")).toBe(true);

    calls = [];
    const dismissBtn = host.querySelector('button[aria-label="Dismiss"]') as HTMLButtonElement;
    expect(dismissBtn).not.toBeNull();
    await act(async () => { dismissBtn.click(); });
    await flush();

    expect(calls.some((c) => c.method === "meetings.dismiss")).toBe(true);
    expect(calls.some((c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close")).toBe(true);
    expect(calls.some((c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "dock")).toBe(false);
  });

  it("closes the detect card with companion.mode close when a detected prompt clears", async () => {
    resetURL("/?view=companion&mode=dock");
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "detecting",
        title: "Google Meet",
        appName: "Google Meet",
        startedAt: null,
      },
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    expect(calls.some((c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "detect")).toBe(true);

    calls = [];
    todayState = { calendarAccess: true, events: [], live: null };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();

    expect(calls.some((c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close")).toBe(true);
    expect(calls.some((c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "dock")).toBe(false);
  });

  it("shows live audioHealth warning in GlassDockPill on Windows without altering macOS dock", async () => {
    todayState = {
      ...todayState,
      live: {
        ...todayState.live!,
        audioHealth: "Not hearing the other side. Check your system audio device.",
      },
    };
    resetURL("/?view=companion&mode=dock");

    // macOS leaves GlassDockPill clean without the Windows warning badge.
    document.documentElement.classList.remove("platform-win");
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    expect(host.querySelector(".comp-pill.has-warning")).toBeNull();
    expect(host.querySelector(".comp-g-warn")).toBeNull();
    act(() => root.unmount());
    root = createRoot(host);

    // Windows surfaces .has-warning + amber bar flag + clickable warning trigger opening ControlPopover.
    document.documentElement.classList.add("platform-win");
    try {
      await act(async () => {
        root.render(createElement(MeetingsProvider, null, createElement(Companion)));
      });
      await flush();

      expect(host.querySelector(".comp-pill.has-warning")).not.toBeNull();
      expect(host.querySelector('.comp-g-bars[data-warning="true"]')).not.toBeNull();
      const warnBtn = host.querySelector(".comp-g-warn") as HTMLButtonElement;
      expect(warnBtn).not.toBeNull();
      expect(warnBtn.getAttribute("aria-label")).toContain("Not hearing the other side");

      await act(async () => { warnBtn.click(); });
      await flush();
      expect(host.querySelector(".comp-pop-warn")?.textContent).toContain("Not hearing the other side");
    } finally {
      document.documentElement.classList.remove("platform-win");
    }
  });

  it("dismisses a calendar-now prompt with eventId and closes when host-opened detect clears", async () => {
    resetURL("/?view=companion&mode=detect");
    todayState = {
      calendarAccess: true,
      events: [
        {
          id: "ev-now-1",
          title: "Design Critique",
          start: new Date(Date.now() - 5 * 60_000).toISOString(),
          end: new Date(Date.now() + 25 * 60_000).toISOString(),
          url: "https://meet.google.com/abc-defg-hij",
          attendees: 4,
        },
      ],
      live: null,
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    expect(host.querySelector(".comp-detect")).not.toBeNull();
    const notNowBtn = host.querySelector('button[aria-label="Not now"]') as HTMLButtonElement;
    expect(notNowBtn).not.toBeNull();
    await act(async () => { notNowBtn.click(); });
    await flush();

    expect(
      calls.some(
        (c) =>
          c.method === "meetings.dismiss" &&
          (c.params as { eventId?: string } | undefined)?.eventId === "ev-now-1",
      ),
    ).toBe(true);
    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close",
      ),
    ).toBe(true);

    // Host opens detect directly (?mode=detect) for a detected call that is later cancelled elsewhere.
    act(() => root.unmount());
    root = createRoot(host);
    calls = [];
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "detecting",
        title: "Google Meet",
        appName: "Google Meet",
        startedAt: null,
      },
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    calls = [];

    todayState = { calendarAccess: true, events: [], live: null };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();

    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close",
      ),
    ).toBe(true);
  });

  it("does not close a host-opened detect prompt against a stale idle or pre-open in-flight snapshot", async () => {
    // Reused Companion WebView previously held an idle recording/dock state.
    resetURL("/?view=companion&mode=dock");
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "recording",
        meetingId: "m-old",
        title: "Old Call",
        appName: "Zoom",
        startedAt: new Date(Date.now() - 60_000).toISOString(),
      },
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();

    // Old call stops -> snapshot becomes idle; dock auto-closes.
    todayState = { calendarAccess: true, events: [], live: null };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();
    calls = [];

    // Mock queued deferred responses for the next two meetings.today calls:
    // #1 (pre-open idle refresh) resolves AFTER #2 (host-open refresh) is requested.
    const pendingToday: Array<(json: string) => void> = [];
    const handler = window.webkit?.messageHandlers?.resonant;
    if (!handler) throw new Error("missing resonant handler");
    const origPost = handler.postMessage;
    handler.postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method === "meetings.today" && pendingToday.length < 2) {
        calls.push(msg);
        return await new Promise<string>((resolve) => {
          pendingToday.push(resolve);
        });
      }
      return origPost(msg);
    });

    // An idle refresh starts before the host opens detect.
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    expect(pendingToday).toHaveLength(1);

    // Host pushes companion.mode = detect before the pre-open refresh resolves,
    // which immediately requests a newer sequenced meetings.today refresh (#2).
    await act(async () => {
      window.__resonantPush?.("companion.mode", { mode: "detect" });
    });
    await flush();
    expect(pendingToday).toHaveLength(2);

    // Pre-open idle refresh #1 now lands: it must be ignored without closing the prompt.
    await act(async () => {
      pendingToday[0](JSON.stringify({ calendarAccess: true, events: [], live: null }));
    });
    await flush();

    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close",
      ),
    ).toBe(false);

    // Host-open refresh #2 lands with the fresh detecting snapshot -> DetectCard stays open.
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "detecting",
        title: "Meet - abc-defg-hij",
        appName: "Google Meet",
        startedAt: null,
      },
    };
    await act(async () => {
      pendingToday[1](JSON.stringify(todayState));
    });
    await flush();

    expect(host.querySelector(".comp-detect")).not.toBeNull();
    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close",
      ),
    ).toBe(false);

    // Once a subsequent refresh confirms idle, it closes cleanly.
    todayState = { calendarAccess: true, events: [], live: null };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();

    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close",
      ),
    ).toBe(true);
  });

  it("does not reopen detect over a host-opened dock transition against a stale detecting snapshot", async () => {
    resetURL("/?view=companion&mode=detect");
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "detecting",
        title: "Meet - abc-defg-hij",
        appName: "Google Meet",
        startedAt: null,
      },
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    expect(host.querySelector(".comp-detect")).not.toBeNull();
    calls = [];

    const pendingToday: Array<(json: string) => void> = [];
    const handler = window.webkit?.messageHandlers?.resonant;
    if (!handler) throw new Error("missing resonant handler");
    const origPost = handler.postMessage;
    handler.postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method === "meetings.today" && pendingToday.length < 2) {
        calls.push(msg);
        return await new Promise<string>((resolve) => {
          pendingToday.push(resolve);
        });
      }
      return origPost(msg);
    });

    // Stale detecting refresh begins before the host switches Companion to dock.
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    expect(pendingToday).toHaveLength(1);

    // Host switches Companion to dock after recording starts; requests a newer refresh (#2).
    await act(async () => {
      window.__resonantPush?.("companion.mode", { mode: "dock" });
    });
    await flush();
    expect(pendingToday).toHaveLength(2);

    // Pre-transition stale detecting snapshot #1 lands: must NOT reopen detect.
    await act(async () => {
      pendingToday[0](JSON.stringify(todayState));
    });
    await flush();

    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "detect",
      ),
    ).toBe(false);

    // Post-transition refresh #2 lands with active recording -> dock pill renders cleanly.
    todayState = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "recording",
        meetingId: "m-new",
        title: "Meet - abc-defg-hij",
        appName: "Google Meet",
        startedAt: new Date().toISOString(),
      },
    };
    await act(async () => {
      pendingToday[1](JSON.stringify(todayState));
    });
    await flush();

    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "detect",
      ),
    ).toBe(false);
    expect(host.querySelector(".comp-pill")).not.toBeNull();
  });

  it("does not close companion after async calendar dismissal when a newer detected prompt or retryable error arrives", async () => {
    // Case A: Newer detected prompt lands with the deferred meetings.dismiss response.
    resetURL("/?view=companion&mode=detect");
    todayState = {
      calendarAccess: true,
      events: [
        {
          id: "ev-stale-1",
          title: "Stale Standup",
          start: new Date(Date.now() - 5 * 60_000).toISOString(),
          end: new Date(Date.now() + 25 * 60_000).toISOString(),
          url: "https://meet.google.com/aaa-bbbb-ccc",
          attendees: 3,
        },
      ],
      live: null,
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    expect(host.querySelector(".comp-detect")).not.toBeNull();
    calls = [];

    let resolveDismissA: ((json: string) => void) | null = null;
    const handler = window.webkit?.messageHandlers?.resonant;
    if (!handler) throw new Error("missing resonant handler");
    const origPost = handler.postMessage;
    handler.postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      calls.push(msg);
      if (msg.method === "meetings.dismiss") {
        return await new Promise<string>((resolve) => {
          resolveDismissA = resolve;
        });
      }
      return origPost(msg);
    });

    const notNowA = host.querySelector('button[aria-label="Not now"]') as HTMLButtonElement;
    expect(notNowA).not.toBeNull();
    await act(async () => { notNowA.click(); });
    expect(resolveDismissA).not.toBeNull();

    const newerDetect = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "detecting",
        title: "Meet - xyz-uvwx-rst",
        appName: "Google Meet",
        startedAt: null,
      },
    };
    await act(async () => {
      resolveDismissA!(JSON.stringify(newerDetect));
    });
    await flush();

    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close",
      ),
    ).toBe(false);
    expect(host.querySelector(".comp-detect")).not.toBeNull();

    // Case B: Retryable error is preserved in the deferred meetings.dismiss response.
    act(() => root.unmount());
    root = createRoot(host);
    resetURL("/?view=companion&mode=detect");
    todayState = {
      calendarAccess: true,
      events: [
        {
          id: "ev-stale-2",
          title: "Retry Call",
          start: new Date(Date.now() - 5 * 60_000).toISOString(),
          end: new Date(Date.now() + 25 * 60_000).toISOString(),
          url: "https://zoom.us/j/555123",
          attendees: 2,
        },
      ],
      live: null,
    };
    handler.postMessage = origPost;
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    expect(host.querySelector(".comp-detect")).not.toBeNull();
    calls = [];

    let resolveDismissB: ((json: string) => void) | null = null;
    handler.postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      calls.push(msg);
      if (msg.method === "meetings.dismiss") {
        return await new Promise<string>((resolve) => {
          resolveDismissB = resolve;
        });
      }
      return origPost(msg);
    });

    const notNowB = host.querySelector('button[aria-label="Not now"]') as HTMLButtonElement;
    expect(notNowB).not.toBeNull();
    await act(async () => { notNowB.click(); });
    expect(resolveDismissB).not.toBeNull();

    const preservedError = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "error",
        title: "Zoom Call",
        appName: "Zoom",
        error: "Transcription failed",
        startedAt: null,
      },
    };
    await act(async () => {
      resolveDismissB!(JSON.stringify(preservedError));
    });
    await flush();

    expect(
      calls.some(
        (c) => c.method === "companion.mode" && (c.params as { mode?: string })?.mode === "close",
      ),
    ).toBe(false);
    expect(host.querySelector(".comp-detect.is-err")).not.toBeNull();
  });

  it("hides DetectCard during active recording and starting phases", async () => {
    resetURL("?mode=detect");

    // Recording phase in native runtime must not render DetectCard.
    todayState = {
      ...todayState,
      live: {
        ...todayState.live!,
        phase: "recording",
      },
    };
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    expect(host.querySelector(".comp-detect")).toBeNull();
    expect(host.innerHTML).toBe("");

    // Starting phase in native runtime must also not render DetectCard.
    todayState = {
      ...todayState,
      live: {
        ...todayState.live!,
        phase: "starting",
      },
    };
    await act(async () => {
      root.unmount();
      root = createRoot(host);
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    expect(host.querySelector(".comp-detect")).toBeNull();
    expect(host.innerHTML).toBe("");

    // Detecting phase still renders DetectCard normally.
    todayState = {
      ...todayState,
      live: {
        phase: "detecting",
        meetingId: null,
        title: "Standup",
        appName: "Google Meet",
        startedAt: null,
        status: null,
        paused: false,
        activeSeconds: null,
        clockStartedAt: null,
        eventId: null,
        detectUrl: "https://meet.google.com/abc-defg-hij",
      },
    };
    await act(async () => {
      root.unmount();
      root = createRoot(host);
      root.render(createElement(MeetingsProvider, null, createElement(Companion)));
    });
    await flush();
    expect(host.querySelector(".comp-detect")).not.toBeNull();
  });
});
