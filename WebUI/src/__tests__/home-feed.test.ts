// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "../App";
import type { FeedItem, HomeSnapshot, LiveMeeting, MeetingEvent, MeetingsToday } from "../bridge";
import {
  buildFeedGroups,
  formatFeedTime,
  localDayKey,
  rowHoverMeta,
  upcomingEventsForToday,
  upcomingHoverMeta,
  upcomingRestStatus,
} from "../homeFeed";
import { MeetingsProvider } from "../meetings";
import { DEFAULT_SIDEBAR_ORDER } from "../sidebarOrder";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

// Tuesday Dec 8, 2026 10:00:00 local time.
const NOW_DATE = new Date(2026, 11, 8, 10, 0, 0, 0);
const NOW_MS = NOW_DATE.getTime();

function localIso(dayOffset: number, hour: number, minute: number): string {
  const d = new Date(NOW_DATE);
  d.setDate(d.getDate() + dayOffset);
  d.setHours(hour, minute, 0, 0);
  return d.toISOString();
}

function makeItem(
  over: Partial<FeedItem> & Pick<FeedItem, "id" | "kind" | "date">,
): FeedItem {
  return {
    title: over.kind === "meeting" ? `Meeting ${over.id}` : "",
    text: `Text for ${over.id}`,
    appName: null,
    bundleId: null,
    url: null,
    durationSeconds: over.kind === "meeting" ? 1800 : 6,
    wordCount: over.kind === "meeting" ? 450 : 12,
    ...over,
  };
}

function makeEvent(
  over: Partial<MeetingEvent> & Pick<MeetingEvent, "id" | "title" | "start" | "end">,
): MeetingEvent {
  return {
    url: "https://meet.google.com/abc-defg-hij",
    attendees: 3,
    recordedMeetingId: null,
    ...over,
  };
}

describe("homeFeed pure grouping and upcoming helpers", () => {
  it("groups meetings at the top of Today (with upcoming first) and Yesterday", () => {
    const items: FeedItem[] = [
      makeItem({ id: "t-dict-new", kind: "dictation", date: localIso(0, 9, 50) }),
      makeItem({ id: "t-mtg-1", kind: "meeting", title: "Morning Standup", date: localIso(0, 9, 0) }),
      makeItem({ id: "t-cmd-1", kind: "command", date: localIso(0, 8, 30), appName: "Claude Code" }),
      makeItem({ id: "t-mtg-2", kind: "meeting", title: "Breakfast Sync", date: localIso(0, 8, 0) }),
      makeItem({ id: "y-dict-1", kind: "dictation", date: localIso(-1, 17, 15) }),
      makeItem({ id: "y-mtg-1", kind: "meeting", title: "Design Review", date: localIso(-1, 15, 0) }),
      makeItem({ id: "y-memo-1", kind: "memo", title: "Walk memo", date: localIso(-1, 12, 0) }),
    ];
    const events: MeetingEvent[] = [
      makeEvent({ id: "ev-later", title: "Afternoon 1:1", start: localIso(0, 14, 0), end: localIso(0, 14, 30) }),
      makeEvent({ id: "ev-now", title: "Weekly Onboarding", start: localIso(0, 9, 50), end: localIso(0, 10, 20) }),
      makeEvent({ id: "ev-soon", title: "Product Triage", start: localIso(0, 10, 10), end: localIso(0, 10, 40) }),
    ];

    const groups = buildFeedGroups({ items, events, live: null, nowMs: NOW_MS, groupHomeMeetings: true });
    expect(groups).toHaveLength(2);

    const [today, yesterday] = groups;
    expect(today?.label).toBe("Today");
    expect(today?.groupMeetingsAtTop).toBe(true);
    expect(today?.upcomingEvents.map((e) => e.id)).toEqual(["ev-now", "ev-soon", "ev-later"]);
    expect(today?.meetings.map((m) => m.id)).toEqual(["t-mtg-1", "t-mtg-2"]);
    expect(today?.otherItems.map((i) => i.id)).toEqual(["t-dict-new", "t-cmd-1"]);
    expect(today?.totalCount).toBe(7);

    expect(yesterday?.label).toBe("Yesterday");
    expect(yesterday?.groupMeetingsAtTop).toBe(true);
    expect(yesterday?.upcomingEvents).toEqual([]);
    expect(yesterday?.meetings.map((m) => m.id)).toEqual(["y-mtg-1"]);
    expect(yesterday?.otherItems.map((i) => i.id)).toEqual(["y-dict-1", "y-memo-1"]);
    expect(yesterday?.totalCount).toBe(3);
  });

  it("synthesizes Today at the top in the morning when only Yesterday items and Today upcoming meetings exist", () => {
    const items: FeedItem[] = [
      makeItem({ id: "y-dict", kind: "dictation", date: localIso(-1, 18, 0) }),
      makeItem({ id: "y-mtg", kind: "meeting", title: "Yesterday Wrap", date: localIso(-1, 16, 0) }),
    ];
    const events: MeetingEvent[] = [
      makeEvent({ id: "ev-next", title: "Morning Sync", start: localIso(0, 10, 12), end: localIso(0, 10, 45) }),
    ];

    const groups = buildFeedGroups({ items, events, live: null, nowMs: NOW_MS, groupHomeMeetings: true });
    expect(groups.map((g) => g.label)).toEqual(["Today", "Yesterday"]);

    expect(groups[0]?.key).toBe(localDayKey(NOW_DATE));
    expect(groups[0]?.groupMeetingsAtTop).toBe(false);
    expect(groups[0]?.upcomingEvents.map((e) => e.id)).toEqual(["ev-next"]);
    expect(groups[0]?.items).toEqual([]);
    expect(groups[0]?.totalCount).toBe(1);

    expect(groups[1]?.groupMeetingsAtTop).toBe(true);
    expect(groups[1]?.meetings.map((m) => m.id)).toEqual(["y-mtg"]);
    expect(groups[1]?.otherItems.map((i) => i.id)).toEqual(["y-dict"]);
  });

  it("groups earlier days with mixed items and skips nested wrapper on meeting-only or dictation-only days", () => {
    const items: FeedItem[] = [
      makeItem({ id: "d2-mtg", kind: "meeting", date: localIso(-2, 11, 0) }),
      makeItem({ id: "d3-dict", kind: "dictation", date: localIso(-3, 14, 0) }),
      makeItem({ id: "d3-mtg", kind: "meeting", date: localIso(-3, 10, 0) }),
      makeItem({ id: "d4-dict", kind: "dictation", date: localIso(-4, 9, 0) }),
    ];

    const groups = buildFeedGroups({ items, events: [], live: null, nowMs: NOW_MS, groupHomeMeetings: true });
    expect(groups).toHaveLength(3);
    expect(groups[0]?.groupMeetingsAtTop).toBe(false); // meetings-only day
    expect(groups[1]?.groupMeetingsAtTop).toBe(true); // 3 days ago mixed
    expect(groups[1]?.meetings.map((m) => m.id)).toEqual(["d3-mtg"]);
    expect(groups[1]?.otherItems.map((i) => i.id)).toEqual(["d3-dict"]);
    expect(groups[2]?.groupMeetingsAtTop).toBe(false); // dictations-only day
  });

  it("excludes past events, non-today events, and deduplicates already recorded meetings", () => {
    const todayMeetings: FeedItem[] = [
      makeItem({ id: "M-REC-1", kind: "meeting", date: localIso(0, 9, 0) }),
      makeItem({ id: "m-live-saved", kind: "meeting", date: localIso(0, 9, 45) }),
    ];
    const events: MeetingEvent[] = [
      makeEvent({ id: "ev-past", title: "Ended Standup", start: localIso(0, 8, 0), end: localIso(0, 8, 30) }),
      makeEvent({ id: "ev-tomorrow", title: "Tomorrow Planning", start: localIso(1, 10, 0), end: localIso(1, 11, 0) }),
      makeEvent({
        id: "ev-rec-match",
        title: "Already Recorded",
        start: localIso(0, 9, 45),
        end: localIso(0, 10, 30),
        recordedMeetingId: "m-rec-1",
      }),
      makeEvent({
        id: "ev-live-saved",
        title: "Live Already Saved",
        start: localIso(0, 9, 50),
        end: localIso(0, 10, 30),
      }),
      makeEvent({ id: "ev-keep", title: "Next Design Call", start: localIso(0, 11, 0), end: localIso(0, 11, 30) }),
    ];
    const live: LiveMeeting = {
      phase: "recording",
      title: "Live Already Saved",
      appName: "Zoom",
      startedAt: localIso(0, 9, 50),
      eventId: "ev-live-saved",
      meetingId: "M-LIVE-SAVED",
    };

    const upcoming = upcomingEventsForToday(events, todayMeetings, live, NOW_MS);
    expect(upcoming.map((e) => e.id)).toEqual(["ev-keep"]);
  });

  it("computes upcoming rest status, hover meta, and row hover meta", () => {
    const ev = makeEvent({
      id: "ev-live",
      title: "Customer Demo",
      start: localIso(0, 9, 50),
      end: localIso(0, 10, 30),
      attendees: 4,
    });
    const recLive: LiveMeeting = {
      phase: "recording",
      title: "Customer Demo",
      appName: "Google Meet",
      startedAt: new Date(NOW_MS - 125_000).toISOString(),
      clockStartedAt: new Date(NOW_MS - 125_000).toISOString(),
      eventId: "ev-live",
      meetingId: "m-unsaved",
      paused: false,
    };

    const upcoming = upcomingEventsForToday([ev], [], recLive, NOW_MS);
    expect(upcoming.map((e) => e.id)).toEqual(["ev-live"]);
    expect(upcomingRestStatus(ev, NOW_MS, recLive)).toEqual({ text: "Recording · 2:05", tone: "recording" });

    const pausedLive: LiveMeeting = { ...recLive, paused: true, activeSeconds: 90 };
    expect(upcomingRestStatus(ev, NOW_MS, pausedLive)).toEqual({ text: "Paused · 1:30", tone: "paused" });

    const procLive: LiveMeeting = { ...recLive, phase: "processing" };
    expect(upcomingRestStatus(ev, NOW_MS, procLive)).toEqual({ text: "Saving…", tone: "processing" });

    const soonEv = makeEvent({
      id: "ev-soon",
      title: "Soon Sync",
      start: new Date(NOW_MS + 10 * 60_000).toISOString(),
      end: new Date(NOW_MS + 40 * 60_000).toISOString(),
      attendees: 2,
    });
    expect(upcomingRestStatus(soonEv, NOW_MS, null)).toEqual({ text: "in 10 min", tone: "soon" });

    const nowEv = makeEvent({
      id: "ev-now",
      title: "Now Sync",
      start: new Date(NOW_MS - 5 * 60_000).toISOString(),
      end: new Date(NOW_MS + 25 * 60_000).toISOString(),
      attendees: 1,
    });
    expect(upcomingRestStatus(nowEv, NOW_MS, null)).toEqual({ text: "now", tone: "now" });

    const laterEv = makeEvent({
      id: "ev-later",
      title: "Later Sync",
      start: new Date(NOW_MS + 120 * 60_000).toISOString(),
      end: new Date(NOW_MS + 150 * 60_000).toISOString(),
      attendees: 4,
    });
    expect(upcomingRestStatus(laterEv, NOW_MS, null)).toEqual({ text: "", tone: "later" });

    expect(upcomingHoverMeta(ev)).toBe(`until ${formatFeedTime(ev.end)} · 4 people`);
    expect(upcomingHoverMeta(nowEv)).toBe(`until ${formatFeedTime(nowEv.end)}`);

    expect(
      rowHoverMeta({ kind: "meeting", durationText: "30m", wordCount: 4100, where: "Zoom", botName: null }),
    ).toEqual({ text: "30m · 4,100 words", mono: true });
    expect(rowHoverMeta({ kind: "meeting", durationText: "", wordCount: null, where: null, botName: null })).toBeNull();
    expect(rowHoverMeta({ kind: "memo", durationText: "2:14", wordCount: 310, where: null, botName: null })).toEqual({
      text: "2:14 · 310 words",
      mono: true,
    });
    expect(rowHoverMeta({ kind: "memo", durationText: "", wordCount: null, where: null, botName: null })).toEqual({
      text: "Memo",
      mono: false,
    });
    expect(
      rowHoverMeta({ kind: "command", durationText: "8s", wordCount: 17, where: "Terminal", botName: "Claude Code" }),
    ).toEqual({ text: "Claude Code", mono: false });
    expect(
      rowHoverMeta({ kind: "command", durationText: "", wordCount: null, where: null, botName: null }),
    ).toEqual({ text: "Command", mono: false });
    expect(
      rowHoverMeta({ kind: "dictation", durationText: "9s", wordCount: 21, where: "Slack", botName: null }),
    ).toEqual({ text: "Slack", mono: false });
    expect(
      rowHoverMeta({ kind: "dictation", durationText: "", wordCount: null, where: null, botName: null }),
    ).toEqual({ text: "Dictation", mono: false });
  });

  it("disables upcoming injection and meeting hoisting when groupHomeMeetings is false, and merges out-of-order day items", () => {
    const items: FeedItem[] = [
      makeItem({ id: "t-dict-1", kind: "dictation", date: localIso(0, 9, 45) }),
      makeItem({ id: "y-dict-1", kind: "dictation", date: localIso(-1, 16, 0) }),
      // Out-of-order item for Today (like commands appended at the end of MOCK_SNAPSHOT).
      makeItem({ id: "t-cmd-late", kind: "command", date: localIso(0, 9, 55) }),
      makeItem({ id: "t-mtg-1", kind: "meeting", date: localIso(0, 9, 0) }),
    ];
    const events: MeetingEvent[] = [
      makeEvent({ id: "ev-1", title: "Upcoming Sync", start: localIso(0, 11, 0), end: localIso(0, 11, 30) }),
    ];

    const groups = buildFeedGroups({ items, events, live: null, nowMs: NOW_MS, groupHomeMeetings: false });
    expect(groups).toHaveLength(2);
    expect(groups[0]?.label).toBe("Today");
    expect(groups[0]?.upcomingEvents).toEqual([]);
    expect(groups[0]?.groupMeetingsAtTop).toBe(false);
    expect(groups[0]?.items.map((i) => i.id)).toEqual(["t-cmd-late", "t-dict-1", "t-mtg-1"]);
  });
});

describe("Homepage All view DOM integration", () => {
  let host: HTMLDivElement;
  let root: Root;

  const flush = async () => {
    for (let i = 0; i < 6; i += 1) {
      await act(async () => {
        await new Promise((r) => setTimeout(r, 0));
      });
    }
  };

  function setupMockApp(opts: {
    items: FeedItem[];
    events: MeetingEvent[];
    live?: LiveMeeting | null;
  }) {
    const rpcCalls: { method: string; params: Record<string, unknown> | null }[] = [];
    const snapshot: HomeSnapshot = {
      firstName: "Thomas",
      wordsToday: 300,
      counts: {
        dictation: opts.items.filter((i) => i.kind === "dictation").length,
        meeting: opts.items.filter((i) => i.kind === "meeting").length,
        memo: opts.items.filter((i) => i.kind === "memo").length,
        command: opts.items.filter((i) => i.kind === "command").length,
      },
      items: opts.items,
      folders: [],
      templates: [],
      rules: [],
      people: [],
      companies: [],
      hiddenPeople: [],
      hiddenCompanies: [],
      tags: [],
      selfEmails: [],
      ownDomains: ["resonant.ai"],
      sidebarCollapsedSections: [],
      sidebarHiddenShortcuts: [],
      sidebarOrder: DEFAULT_SIDEBAR_ORDER,
      isRecording: false,
      recordingStartedAt: null,
    };
    let currentToday: MeetingsToday = {
      calendarAccess: true,
      events: opts.events,
      live: opts.live ?? null,
    };

    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (body: unknown) => {
            const msg = body as { method: string; params: Record<string, unknown> | null };
            rpcCalls.push(msg);
            switch (msg.method) {
              case "home.snapshot":
                return JSON.stringify(snapshot);
              case "meetings.today":
                return JSON.stringify(currentToday);
              case "meetings.join":
                return JSON.stringify({ ok: true });
              case "meetings.record":
                currentToday = {
                  ...currentToday,
                  live: {
                    phase: "recording",
                    title: "Product Sync",
                    appName: "Google Meet",
                    startedAt: new Date(NOW_MS).toISOString(),
                    eventId: String(msg.params?.eventId ?? ""),
                  },
                };
                return JSON.stringify(currentToday);
              case "settings.full":
                return JSON.stringify({
                  hotkeyTrigger: "fn",
                  hotkeyTriggerLabel: "fn (Globe)",
                  hotkeyMode: "hold",
                  hotkeyShortcutsLegend: [],
                  aiCommandsEnabled: true,
                });
              case "mcp.status":
                return JSON.stringify({ enabled: false, active: false, scriptPath: null, registeredClients: [], configJson: "", codexToml: "", claudeCliCommand: "" });
              case "app.updateState":
                return JSON.stringify({ available: false, version: null, displayVersion: null, phase: null, title: null, subtitle: null, canRelaunch: false });
              case "commands.targets":
              case "commands.webhooks.list":
                return JSON.stringify([]);
              default:
                return JSON.stringify({ ok: true });
            }
          }),
        },
      },
    };
    return rpcCalls;
  }

  beforeEach(() => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(NOW_DATE);
    localStorage.clear();
    window.history.replaceState(null, "", "/");
    vi.stubGlobal("matchMedia", (query: string) => ({
      matches: true,
      media: query,
      addEventListener() {},
      removeEventListener() {},
    }));
    Element.prototype.scrollTo = vi.fn();
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => {
      root.unmount();
    });
    host.remove();
    delete window.webkit;
    localStorage.clear();
    delete (Element.prototype as { scrollTo?: unknown }).scrollTo;
    vi.unstubAllGlobals();
    vi.useRealTimers();
  });

  it("renders flat hairline rows with meetings split from other items in Today and Yesterday", async () => {
    setupMockApp({
      items: [
        makeItem({ id: "t-dict", kind: "dictation", text: "Today dictation", date: localIso(0, 9, 50) }),
        makeItem({ id: "t-mtg", kind: "meeting", title: "Today Sync", date: localIso(0, 9, 0) }),
        makeItem({ id: "y-dict", kind: "dictation", text: "Yesterday dictation", date: localIso(-1, 17, 0) }),
        makeItem({ id: "y-mtg", kind: "meeting", title: "Yesterday Design", date: localIso(-1, 15, 0) }),
      ],
      events: [
        makeEvent({ id: "ev-now", title: "Live Standup", start: localIso(0, 9, 55), end: localIso(0, 10, 25) }),
        makeEvent({ id: "ev-later", title: "Afternoon 1:1", start: localIso(0, 14, 0), end: localIso(0, 14, 30) }),
      ],
    });

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    const dayBlocks = [...host.querySelectorAll<HTMLElement>("[data-day-key]")];
    expect(dayBlocks).toHaveLength(2);
    expect(dayBlocks[0]?.querySelector(".group-h")?.textContent).toBe("Today");
    expect(dayBlocks[1]?.querySelector(".group-h")?.textContent).toBe("Yesterday");
    expect(host.querySelectorAll("[data-feed-meetings]")).toHaveLength(0);

    // Today renders one flat .rows list with ev-now, ev-later, t-mtg, hairline split, t-dict.
    const todayChildren = [...(dayBlocks[0]?.querySelectorAll<HTMLElement>(":scope > .rows > *") ?? [])];
    expect(
      todayChildren.map((el) =>
        el.hasAttribute("data-feed-split")
          ? "split"
          : (el.getAttribute("data-upcoming-event-id") ?? el.getAttribute("data-item-id")),
      ),
    ).toEqual(["ev-now", "ev-later", "t-mtg", "split", "t-dict"]);

    const nowRow = todayChildren[0]!;
    expect(nowRow.getAttribute("data-upcoming-tone")).toBe("now");
    expect(nowRow.querySelector(".up-ring.is-next")).not.toBeNull();
    expect(nowRow.querySelector(".row-rest.is-next")?.textContent).toBe("now");

    const laterRow = todayChildren[1]!;
    expect(laterRow.getAttribute("data-upcoming-tone")).toBe("later");
    expect(laterRow.querySelector(".up-ring:not(.is-next)")).not.toBeNull();
    expect(laterRow.querySelector(".row-rest")).toBeNull();

    const recMeetingRow = todayChildren[2]!;
    expect(recMeetingRow.querySelector(".sub")).toBeNull();
    expect(recMeetingRow.querySelector(".row-right .n")).toBeNull();
    expect(recMeetingRow.querySelector(".row-right .faces-sm")).toBeNull();
    expect(recMeetingRow.querySelector(".row-acts .row-meta")?.textContent).toBe("30m · 450 words");

    const splitEl = todayChildren[3]!;
    expect(splitEl.getAttribute("role")).toBe("separator");
    expect(splitEl.classList.contains("feed-split")).toBe(true);

    const dictRow = todayChildren[4]!;
    expect(dictRow.classList.contains("row-note")).toBe(true);
    expect(dictRow.querySelector(".sub")).toBeNull();
    expect(dictRow.querySelector(".row-acts .row-meta")?.textContent).toBe("Dictation");

    // Yesterday also groups its meeting at the top above yesterday's dictation with a hairline split.
    const yestChildren = [...(dayBlocks[1]?.querySelectorAll<HTMLElement>(":scope > .rows > *") ?? [])];
    expect(
      yestChildren.map((el) =>
        el.hasAttribute("data-feed-split") ? "split" : el.getAttribute("data-item-id"),
      ),
    ).toEqual(["y-mtg", "split", "y-dict"]);
  });

  it("shows Today upcoming meetings above Yesterday in the morning before any Today recordings", async () => {
    setupMockApp({
      items: [
        makeItem({ id: "y-dict", kind: "dictation", text: "Yesterday note", date: localIso(-1, 18, 0) }),
        makeItem({ id: "y-mtg", kind: "meeting", title: "Yesterday Review", date: localIso(-1, 14, 0) }),
      ],
      events: [
        makeEvent({ id: "ev-morning", title: "Roadmap Kickoff", start: localIso(0, 10, 10), end: localIso(0, 10, 45) }),
      ],
    });

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    const dayBlocks = [...host.querySelectorAll<HTMLElement>("[data-day-key]")];
    expect(dayBlocks).toHaveLength(2);
    expect(dayBlocks[0]?.querySelector(".group-h")?.textContent).toBe("Today");
    expect(dayBlocks[0]?.querySelector("[data-feed-split]")).toBeNull();
    const upcomingRow = dayBlocks[0]?.querySelector<HTMLElement>('[data-upcoming-event-id="ev-morning"]');
    expect(upcomingRow).not.toBeNull();
    expect(upcomingRow?.getAttribute("data-upcoming-tone")).toBe("soon");
    expect(upcomingRow?.querySelector(".up-ring.is-next")).not.toBeNull();
    expect(upcomingRow?.querySelector(".row-rest.is-next")?.textContent).toBe("in 10 min");

    expect(dayBlocks[1]?.querySelector(".group-h")?.textContent).toBe("Yesterday");
    expect(dayBlocks[1]?.querySelector("[data-feed-split]")).not.toBeNull();
  });

  it("sends meetings.join and meetings.record with eventId from upcoming row actions", async () => {
    const rpcCalls = setupMockApp({
      items: [makeItem({ id: "y-dict", kind: "dictation", text: "Yesterday text", date: localIso(-1, 12, 0) })],
      events: [
        makeEvent({
          id: "ev-action",
          title: "Product Sync",
          start: localIso(0, 10, 10),
          end: localIso(0, 10, 45),
          url: "https://meet.google.com/xyz-123",
        }),
      ],
    });

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    const row = host.querySelector<HTMLElement>('[data-upcoming-event-id="ev-action"]');
    const joinBtn = row?.querySelector<HTMLButtonElement>('button[aria-label="Join Product Sync"]');
    const recBtn = row?.querySelector<HTMLButtonElement>('button[aria-label="Record Product Sync"]');
    expect(row?.querySelector(".row-acts-up .row-meta")?.textContent).toMatch(/^until \d{2}:\d{2} · 3 people$/);
    expect(joinBtn?.classList.contains("pri")).toBe(true);
    expect(joinBtn).not.toBeNull();
    expect(recBtn).not.toBeNull();

    await act(async () => {
      joinBtn?.click();
      recBtn?.click();
    });
    await flush();

    expect(rpcCalls.some((c) => c.method === "meetings.join" && c.params?.eventId === "ev-action")).toBe(true);
    expect(rpcCalls.some((c) => c.method === "meetings.record" && c.params?.eventId === "ev-action")).toBe(true);
  });

  it("hides upcoming rows and disables hairline meeting splits on Meetings tab and during search", async () => {
    setupMockApp({
      items: [
        makeItem({ id: "t-dict", kind: "dictation", text: "Hello sync note", date: localIso(0, 9, 50) }),
        makeItem({ id: "t-mtg", kind: "meeting", title: "Morning Sync", date: localIso(0, 9, 0) }),
      ],
      events: [
        makeEvent({ id: "ev-sync", title: "Upcoming Sync", start: localIso(0, 11, 0), end: localIso(0, 11, 30) }),
      ],
    });

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    expect(host.querySelectorAll("[data-upcoming-event-id]")).toHaveLength(1);
    expect(host.querySelectorAll("[data-feed-split]")).toHaveLength(1);

    // Switch to Meetings tab via sidebar shortcut.
    const meetingsNav = [...host.querySelectorAll<HTMLButtonElement>('nav[aria-label="Browse"] button')].find(
      (b) => b.getAttribute("data-ctx-id") === "meeting",
    );
    await act(async () => {
      meetingsNav?.click();
    });
    await flush();

    expect(host.querySelectorAll("[data-upcoming-event-id]")).toHaveLength(0);
    expect(host.querySelectorAll("[data-feed-split]")).toHaveLength(0);

    // Return to All view, then type a search query.
    const homeNav = [...host.querySelectorAll<HTMLButtonElement>('nav[aria-label="Browse"] button')].find(
      (b) => b.getAttribute("data-ctx-id") === "all",
    );
    await act(async () => {
      homeNav?.click();
    });
    await flush();

    expect(host.querySelectorAll("[data-upcoming-event-id]")).toHaveLength(1);
    expect(host.querySelectorAll("[data-feed-split]")).toHaveLength(1);

    const searchInput = host.querySelector<HTMLInputElement>('input[aria-label="Search everything"]');
    expect(searchInput).not.toBeNull();
    const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set;
    await act(async () => {
      setter?.call(searchInput, "sync");
      searchInput?.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await flush();

    expect(host.querySelectorAll("[data-upcoming-event-id]")).toHaveLength(0);
    expect(host.querySelectorAll("[data-feed-split]")).toHaveLength(0);
    expect([...host.querySelectorAll(".row")].map((r) => r.getAttribute("data-item-id"))).toEqual(["t-dict", "t-mtg"]);
  });

  it("clears a Person-page merge card immediately when voice.suggestionsChanged arrives and ignores stale/failed reloads", async () => {
    window.history.replaceState(null, "", "/?person=alex%40acme.com");
    const staleSuggestion = {
      id: "sg-contacts",
      recommendedPrimaryKey: "alex@acme.com",
      confidence: 0.92,
      confidenceTier: "high",
      acousticSimilarity: null,
      reasons: ["Same Contacts card"],
      members: [
        { key: "alex@acme.com", displayName: "Alex Chen", email: "alex@acme.com", hasVoiceprint: false, speechSeconds: 0, meetingCount: 1, isPrimaryRecommended: true, similarityToPrimary: null, aliasEmails: [], sampleCount: 0 },
        { key: "alex@gmail.com", displayName: "Alex C.", email: "alex@gmail.com", hasVoiceprint: false, speechSeconds: 0, meetingCount: 1, isPrimaryRecommended: false, similarityToPrimary: null, aliasEmails: [], sampleCount: 0 },
      ],
      pairwise: [],
    };
    const baseSnapshot: HomeSnapshot = {
      firstName: "Thomas",
      wordsToday: 0,
      counts: { dictation: 0, meeting: 1, memo: 0, command: 0 },
      items: [
        makeItem({
          id: "m-alex",
          kind: "meeting",
          title: "Alex Sync",
          date: localIso(0, 9, 0),
          people: [{ name: "Alex Chen", email: "alex@acme.com" }],
        }),
      ],
      folders: [],
      templates: [],
      rules: [],
      people: [{
        key: "alex@acme.com",
        name: "Alex Chen",
        email: "alex@acme.com",
        domain: "acme.com",
        count: 1,
        lastAt: localIso(0, 9, 0),
        mergeSuggestion: staleSuggestion,
      }],
      companies: [],
      hiddenPeople: [],
      hiddenCompanies: [],
      tags: [],
      selfEmails: [],
      ownDomains: ["resonant.ai"],
      sidebarCollapsedSections: [],
      sidebarHiddenShortcuts: [],
      sidebarOrder: DEFAULT_SIDEBAR_ORDER,
      isRecording: false,
      recordingStartedAt: null,
    };

    let resolveStaleSnapshot!: (value: string) => void;
    let rejectRevokedReload!: (reason?: unknown) => void;
    let snapshotCall = 0;

    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (body: unknown) => {
            const method = typeof body === "object" && body !== null && "method" in body ? body.method : "";
            switch (method) {
              case "home.snapshot": {
                snapshotCall += 1;
                if (snapshotCall === 1) return JSON.stringify(baseSnapshot);
                if (snapshotCall === 2) {
                  return await new Promise<string>((resolve) => { resolveStaleSnapshot = resolve; });
                }
                return await new Promise<string>((_resolve, reject) => { rejectRevokedReload = reject; });
              }
              case "meetings.today":
                return JSON.stringify({ calendarAccess: true, events: [], live: null });
              case "settings.full":
                return JSON.stringify({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
              case "mcp.status":
                return JSON.stringify({ enabled: false, active: false, scriptPath: null, registeredClients: [], configJson: "", codexToml: "", claudeCliCommand: "" });
              case "app.updateState":
                return JSON.stringify({ available: false, version: null, displayVersion: null, phase: null, title: null, subtitle: null, canRelaunch: false });
              case "commands.targets":
              case "commands.webhooks.list":
              case "icons.domains":
              case "icons.people":
                return JSON.stringify({});
              default:
                return JSON.stringify({ ok: true });
            }
          }),
        },
      },
    };

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();
    expect(host.querySelector(".pmc")).not.toBeNull();

    // Start an older reload before revocation, then push voice.suggestionsChanged.
    await act(async () => {
      window.__resonantPush?.("feed.changed", null);
    });
    expect(snapshotCall).toBe(2);

    await act(async () => {
      window.__resonantPush?.("voice.suggestionsChanged", null);
    });
    expect(snapshotCall).toBe(3);
    // Card clears immediately without waiting for the new reload.
    expect(host.querySelector(".pmc")).toBeNull();

    // Resolving the superseded snapshot with the old suggestion does not bring the card back.
    await act(async () => {
      resolveStaleSnapshot(JSON.stringify(baseSnapshot));
    });
    await flush();
    expect(host.querySelector(".pmc")).toBeNull();

    // Failing the post-revocation reload leaves the suggestion card cleared.
    await act(async () => {
      rejectRevokedReload(new Error("reload failed"));
    });
    await flush();
    expect(host.querySelector(".pmc")).toBeNull();
  });
});
