// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "../App";
import type {
  AIStatus,
  FeedItem,
  HomeSnapshot,
  LiveMeeting,
  MeetingDetail,
  MeetingsToday,
} from "../bridge";
import { DeleteItemDialog } from "../components/Organize";
import { MeetingsProvider, notesDraft } from "../meetings";
import { decideLiveMeetingAutoOpen, liveRecordingSessionKey } from "../liveMeetingAutoOpen";
import {
  clearAllMeetingEditDrafts,
  getInitialMeetingDraft,
  mergeNoteField,
} from "../meetingEditDrafts";
import { MeetingDetailScreen } from "../screens/MeetingDetail";
import { PrivacyScreen } from "../screens/Privacy";
import { invalidateFullSettingsCache } from "../settingsCache";
import { DEFAULT_SIDEBAR_ORDER } from "../sidebarOrder";

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true });

function makeLive(overrides: Partial<LiveMeeting> = {}): LiveMeeting {
  return {
    phase: "recording",
    meetingId: "mtg-live-1",
    title: "Weekly Sync",
    appName: "Zoom",
    startedAt: "2026-12-16T09:00:00Z",
    ...overrides,
  };
}

function makeAIStatus(): AIStatus {
  return {
    mode: "auto",
    dictationCleanupEnabled: true,
    useCLIInAuto: true,
    resolvedDictation: { engineId: "cli", label: "Claude Code", detail: "Signed in" },
    resolvedMeetings: { engineId: "cli", label: "Claude Code", detail: "Signed in" },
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
    cli: { preferred: "auto", detected: [] },
  };
}

function makeDetail(over: Partial<MeetingDetail> = {}): MeetingDetail {
  return {
    id: "m1",
    title: "Saved Sync",
    startedAt: "2026-12-03T10:00:00Z",
    endedAt: "2026-12-03T10:30:00Z",
    scheduledStart: null,
    scheduledEnd: null,
    durationSeconds: 1800,
    wordCount: 120,
    appName: "Zoom",
    conferencingURL: null,
    organizer: "Sarah Chen",
    people: [],
    calendarName: "Work",
    summary: "Summary",
    enhancedNotes: "## Overview\n\nExisting AI overview.",
    userNotes: null,
    postMeetingNotes: null,
    actionItems: [],
    bookmarks: [],
    transcript: "**Speaker 1** (0:15)\nHello everyone.",
    hasRefinedTranscript: false,
    hasAudio: false,
    folderId: null,
    ...over,
  };
}

function makeSnapshot(over: Partial<HomeSnapshot> = {}): HomeSnapshot {
  return {
    firstName: "Nik",
    wordsToday: 0,
    counts: { dictation: 0, meeting: 2, memo: 0, command: 0 },
    items: [],
    folders: [],
    templates: [],
    rules: [],
    people: [],
    companies: [],
    tags: [],
    selfEmails: [],
    ownDomains: [],
    sidebarCollapsedSections: [],
    sidebarHiddenShortcuts: [],
    sidebarOrder: DEFAULT_SIDEBAR_ORDER,
    isRecording: false,
    recordingStartedAt: null,
    ...over,
  };
}

function readMessage(body: unknown): { method: string; params: Record<string, unknown> } {
  if (typeof body !== "object" || body === null) {
    return { method: "", params: {} };
  }
  const entries = new Map(Object.entries(body));
  const rawMethod = entries.get("method");
  const rawParams = entries.get("params");
  const method = typeof rawMethod === "string" ? rawMethod : "";
  if (typeof rawParams === "object" && rawParams !== null) {
    return { method, params: Object.fromEntries(Object.entries(rawParams)) };
  }
  return { method, params: {} };
}

function setTextareaValue(el: HTMLTextAreaElement, val: string): void {
  const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value")?.set;
  setter?.call(el, val);
  el.dispatchEvent(new Event("input", { bubbles: true }));
}

function setInputValue(el: HTMLInputElement, val: string): void {
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set;
  setter?.call(el, val);
  el.dispatchEvent(new Event("input", { bubbles: true }));
}

async function flush() {
  for (let i = 0; i < 4; i++) {
    await act(async () => {
      await new Promise((r) => setTimeout(r, 0));
    });
  }
}

describe("liveMeetingAutoOpen", () => {
  it("extracts active session key only for starting or recording phases with non-empty id", () => {
    expect(liveRecordingSessionKey(null)).toBeNull();
    expect(liveRecordingSessionKey(undefined)).toBeNull();
    expect(liveRecordingSessionKey(makeLive({ phase: "detecting" }))).toBeNull();
    expect(liveRecordingSessionKey(makeLive({ phase: "processing" }))).toBeNull();
    expect(liveRecordingSessionKey(makeLive({ phase: "saved" }))).toBeNull();
    expect(liveRecordingSessionKey(makeLive({ phase: "error" }))).toBeNull();
    expect(liveRecordingSessionKey(makeLive({ meetingId: "  " }))).toBeNull();
    expect(liveRecordingSessionKey(makeLive({ phase: "starting", meetingId: "mtg-1" }))).toBe("mtg-1");
    expect(liveRecordingSessionKey(makeLive({ phase: "recording", meetingId: "mtg-2" }))).toBe("mtg-2");
  });

  it("opens once per live recording session and does not yank user away afterward", () => {
    const first = decideLiveMeetingAutoOpen({
      live: makeLive(),
      enabled: true,
      alreadyOpenedKey: null,
      currentView: "feed",
      currentMeetingId: null,
      hasExplicitInitialRoute: false,
      hasDirtyEditor: false,
    });
    expect(first).toEqual({ action: "open", meetingId: "mtg-live-1", key: "mtg-live-1" });

    // User navigated back to feed while the same recording continues.
    const navigatedAway = decideLiveMeetingAutoOpen({
      live: makeLive(),
      enabled: true,
      alreadyOpenedKey: "mtg-live-1",
      currentView: "feed",
      currentMeetingId: null,
      hasExplicitInitialRoute: false,
      hasDirtyEditor: false,
    });
    expect(navigatedAway).toEqual({ action: "noop" });
  });

  it("marks instead of re-opening when already viewing the live meeting", () => {
    const decision = decideLiveMeetingAutoOpen({
      live: makeLive(),
      enabled: true,
      alreadyOpenedKey: null,
      currentView: "meeting",
      currentMeetingId: "mtg-live-1",
      hasExplicitInitialRoute: false,
      hasDirtyEditor: false,
    });
    expect(decision).toEqual({ action: "mark", key: "mtg-live-1" });
  });

  it("resets when recording ends so the next call auto-opens again", () => {
    const reset = decideLiveMeetingAutoOpen({
      live: makeLive({ phase: "saved" }),
      enabled: true,
      alreadyOpenedKey: "mtg-live-1",
      currentView: "feed",
      currentMeetingId: null,
      hasExplicitInitialRoute: false,
      hasDirtyEditor: false,
    });
    expect(reset).toEqual({ action: "reset" });

    const nextCall = decideLiveMeetingAutoOpen({
      live: makeLive({ meetingId: "mtg-live-2" }),
      enabled: true,
      alreadyOpenedKey: null,
      currentView: "feed",
      currentMeetingId: null,
      hasExplicitInitialRoute: false,
      hasDirtyEditor: false,
    });
    expect(nextCall).toEqual({ action: "open", meetingId: "mtg-live-2", key: "mtg-live-2" });
  });

  it("respects disabled preference and explicit initial deep links", () => {
    expect(
      decideLiveMeetingAutoOpen({
        live: makeLive(),
        enabled: false,
        alreadyOpenedKey: null,
        currentView: "feed",
        currentMeetingId: null,
        hasExplicitInitialRoute: false,
        hasDirtyEditor: false,
      }),
    ).toEqual({ action: "noop" });

    expect(
      decideLiveMeetingAutoOpen({
        live: makeLive(),
        enabled: true,
        alreadyOpenedKey: null,
        currentView: "settings",
        currentMeetingId: null,
        hasExplicitInitialRoute: true,
        hasDirtyEditor: false,
      }),
    ).toEqual({ action: "noop" });
  });

  it("defers auto-open while a dirty editor is open and opens once cleared", () => {
    expect(
      decideLiveMeetingAutoOpen({
        live: makeLive(),
        enabled: true,
        alreadyOpenedKey: null,
        currentView: "meeting",
        currentMeetingId: "m-saved",
        hasExplicitInitialRoute: false,
        hasDirtyEditor: true,
      }),
    ).toEqual({ action: "noop" });

    expect(
      decideLiveMeetingAutoOpen({
        live: makeLive(),
        enabled: true,
        alreadyOpenedKey: null,
        currentView: "meeting",
        currentMeetingId: "m-saved",
        hasExplicitInitialRoute: false,
        hasDirtyEditor: false,
      }),
    ).toEqual({ action: "open", meetingId: "mtg-live-1", key: "mtg-live-1" });
  });
});

describe("MeetingDetailScreen and App live meeting protections", () => {
  let root: Root;
  let host: HTMLDivElement;
  let details: Map<string, MeetingDetail>;
  let todayState: MeetingsToday;
  let todayPromiseOverride: Promise<MeetingsToday> | null;
  let updatePromiseOverride: Promise<MeetingDetail> | null;
  let regeneratePromiseOverride: Promise<MeetingDetail> | null;
  let captureScreenPromiseOverride: Promise<{ ok: boolean; scene: null; error?: string | null }> | null;
  let notesHandler: ((params: Record<string, unknown>) => Promise<{ ok: boolean }>) | null;
  let calls: { method: string; params: Record<string, unknown> }[];

  function installBridge() {
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (body: unknown) => {
            const msg = readMessage(body);
            calls.push(msg);
            if (msg.method === "home.snapshot") {
              return JSON.stringify(makeSnapshot());
            }
            if (msg.method === "settings.full") {
              return JSON.stringify({
                hotkeyTrigger: "fn",
                hotkeyTriggerLabel: "fn",
                hotkeyMode: "hold",
                hotkeyShortcutsLegend: [],
                meetingAutoOpenLiveNotes: true,
              });
            }
            if (msg.method === "meetings.today") {
              if (todayPromiseOverride) {
                const pending = todayPromiseOverride;
                todayPromiseOverride = null;
                return JSON.stringify(await pending);
              }
              return JSON.stringify(todayState);
            }
            if (msg.method === "meetings.detail") {
              const id = typeof msg.params.id === "string" ? msg.params.id : "";
              const found = details.get(id);
              if (!found) throw new Error(`Unknown meeting ${id}`);
              return JSON.stringify(found);
            }
            if (msg.method === "meetings.update") {
              const id = typeof msg.params.id === "string" ? msg.params.id : "";
              const current = details.get(id) ?? makeDetail({ id });
              const expUser =
                msg.params.expectedUserNotes === undefined
                  ? undefined
                  : typeof msg.params.expectedUserNotes === "string"
                    ? msg.params.expectedUserNotes
                    : "";
              const expPost =
                msg.params.expectedPostMeetingNotes === undefined
                  ? undefined
                  : typeof msg.params.expectedPostMeetingNotes === "string"
                    ? msg.params.expectedPostMeetingNotes
                    : "";
              if (
                (expUser !== undefined && (current.userNotes ?? "") !== expUser) ||
                (expPost !== undefined && (current.postMeetingNotes ?? "") !== expPost)
              ) {
                return JSON.stringify({ notesConflict: true, latest: current });
              }
              const updated: MeetingDetail = {
                ...current,
                title: typeof msg.params.customTitle === "string" ? msg.params.customTitle : current.title,
                userNotes: typeof msg.params.userNotes === "string" ? msg.params.userNotes : current.userNotes,
                postMeetingNotes:
                  typeof msg.params.postMeetingNotes === "string"
                    ? msg.params.postMeetingNotes
                    : current.postMeetingNotes,
              };
              details.set(id, updated);
              if (updatePromiseOverride) {
                const pending = updatePromiseOverride;
                updatePromiseOverride = null;
                return JSON.stringify(await pending);
              }
              return JSON.stringify(updated);
            }
            if (msg.method === "meetings.captureScreenNow") {
              if (captureScreenPromiseOverride) {
                const pending = captureScreenPromiseOverride;
                captureScreenPromiseOverride = null;
                return JSON.stringify(await pending);
              }
              return JSON.stringify({ ok: false, scene: null, error: null });
            }
            if (msg.method === "meetings.regenerateNotes") {
              if (regeneratePromiseOverride) {
                const pending = regeneratePromiseOverride;
                regeneratePromiseOverride = null;
                return JSON.stringify(await pending);
              }
              const id = typeof msg.params.id === "string" ? msg.params.id : "";
              const found = details.get(id) ?? makeDetail({ id });
              return JSON.stringify(found);
            }
            if (msg.method === "meetings.notes" && notesHandler) {
              return JSON.stringify(await notesHandler(msg.params));
            }
            if (msg.method === "meetings.stop") {
              todayState = { ...todayState, live: null };
              return JSON.stringify(todayState);
            }
            if (msg.method === "workspace.clear") {
              details.clear();
              return JSON.stringify({ ok: true });
            }
            if (msg.method === "item.delete") {
              const id = typeof msg.params.id === "string" ? msg.params.id : "";
              details.delete(id);
              return JSON.stringify({ ok: true });
            }
            if (msg.method === "privacy.excludedApps") {
              return JSON.stringify({ excluded: [], runningApps: [] });
            }
            if (msg.method === "ai.status") return JSON.stringify(makeAIStatus());
            if (msg.method === "templates.list" || msg.method === "meetings.recipes") {
              return JSON.stringify([]);
            }
            if (msg.method === "vault.list") return JSON.stringify({ items: [], total: 0 });
            return JSON.stringify({ ok: true });
          }),
        },
      },
    };
  }

  beforeEach(() => {
    calls = [];
    notesDraft.reset();
    clearAllMeetingEditDrafts();
    invalidateFullSettingsCache();
    localStorage.clear();
    Element.prototype.scrollTo = () => undefined;
    window.history.replaceState(null, "", "/");
    vi.stubGlobal("matchMedia", (media: string) => ({
      matches: true,
      media,
      addEventListener() {},
      removeEventListener() {},
    }));
    details = new Map([
      ["m1", makeDetail({ id: "m1", title: "Saved Meeting One" })],
      ["m2", makeDetail({ id: "m2", title: "Saved Meeting Two", userNotes: "Persisted two" })],
      ["mtg-live-1", makeDetail({ id: "mtg-live-1", title: "Live Call One", endedAt: null })],
      ["mtg-live-2", makeDetail({ id: "mtg-live-2", title: "Live Call Two", endedAt: null })],
    ]);
    todayState = {
      calendarAccess: true,
      events: [],
      live: null,
      recentContinuable: null,
    };
    todayPromiseOverride = null;
    updatePromiseOverride = null;
    regeneratePromiseOverride = null;
    captureScreenPromiseOverride = null;
    notesHandler = null;
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);
    installBridge();
  });

  afterEach(() => {
    notesDraft.reset();
    act(() => root.unmount());
    host.remove();
    vi.unstubAllGlobals();
  });

  function screenElement(over: {
    id: string;
    initialTab?: "notes" | "transcript" | "screens";
    openSeq?: number;
    onDirtyChange?: (dirty: boolean) => void;
  }) {
    return createElement(
      MeetingsProvider,
      null,
      createElement(MeetingDetailScreen, {
        id: over.id,
        item: undefined,
        folders: [],
        initialTab: over.initialTab ?? "notes",
        initialQuery: "",
        openSeq: over.openSeq,
        backLabel: "Back",
        onBack: vi.fn(),
        onDirtyChange: over.onDirtyChange,
        onOpenPerson: vi.fn(),
        onNewFolder: vi.fn(),
        onEditTags: vi.fn(),
        onDelete: vi.fn(),
      }),
    );
  }

  it("preserves unsaved note drafts per meeting ID across switches and clears on cancel and save", async () => {
    const dirtyStates: boolean[] = [];
    const onDirtyChange = (dirty: boolean) => {
      dirtyStates.push(dirty);
    };

    await act(async () => {
      root.render(screenElement({ id: "m1", onDirtyChange }));
    });
    await flush();

    const addBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Add notes"),
    );
    expect(addBtn).not.toBeUndefined();
    await act(async () => {
      if (addBtn instanceof HTMLElement) addBtn.click();
    });
    await flush();

    const textareas = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    expect(textareas).toHaveLength(2);
    await act(async () => {
      setTextareaValue(textareas[0], "Unsaved draft for meeting one");
    });
    await flush();
    expect(dirtyStates[dirtyStates.length - 1]).toBe(true);

    // Switch to m2 and verify m1's draft doesn't bleed into m2.
    await act(async () => {
      root.render(screenElement({ id: "m2", onDirtyChange }));
    });
    await flush();
    expect(dirtyStates[dirtyStates.length - 1]).toBe(false);
    expect(host.querySelector(".md-notes-edit")).toBeNull();
    expect(host.textContent).toContain("Persisted two");

    // Return to m1 and confirm the draft is automatically restored.
    await act(async () => {
      root.render(screenElement({ id: "m1", onDirtyChange }));
    });
    await flush();
    const restored = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    expect(restored).toHaveLength(2);
    expect(restored[0].value).toBe("Unsaved draft for meeting one");
    expect(dirtyStates[dirtyStates.length - 1]).toBe(true);

    // Cancel clears the draft.
    const cancelBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent === "Cancel",
    );
    await act(async () => {
      if (cancelBtn instanceof HTMLElement) cancelBtn.click();
    });
    await flush();
    expect(dirtyStates[dirtyStates.length - 1]).toBe(false);

    // Re-open, type again, save, and verify draft is cleared.
    const addAgainBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Add notes"),
    );
    await act(async () => {
      if (addAgainBtn instanceof HTMLElement) addAgainBtn.click();
    });
    await flush();
    const saveTextareas = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    await act(async () => {
      setTextareaValue(saveTextareas[0], "Committed note");
    });
    await flush();
    expect(dirtyStates[dirtyStates.length - 1]).toBe(true);

    const saveBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    await act(async () => {
      if (saveBtn instanceof HTMLElement) saveBtn.click();
    });
    await flush();
    expect(dirtyStates[dirtyStates.length - 1]).toBe(false);
    expect(calls.some((c) => c.method === "meetings.update")).toBe(true);
    expect(host.textContent).toContain("Committed note");
  });

  it("re-selects Notes on same live meeting when openSeq increments and disables live notes while starting", async () => {
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "starting", meetingId: "mtg-live-1", title: "Live Call One" }),
      recentContinuable: null,
    };

    await act(async () => {
      root.render(screenElement({ id: "mtg-live-1", openSeq: 1 }));
    });
    await flush();

    const startingEditor = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
    expect(startingEditor).not.toBeNull();
    expect(startingEditor?.disabled).toBe(true);

    todayState = {
      ...todayState,
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One" }),
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();

    const activeEditor = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
    expect(activeEditor?.disabled).toBe(false);

    const transcriptTab = Array.from(host.querySelectorAll('button[role="tab"]')).find((b) =>
      b.textContent?.includes("Transcript"),
    );
    expect(transcriptTab).not.toBeUndefined();
    await act(async () => {
      if (transcriptTab instanceof HTMLElement) transcriptTab.click();
    });
    await flush();
    expect(transcriptTab?.getAttribute("aria-selected")).toBe("true");

    // Reopening the same meeting with the same initialTab="notes" and a new openSeq switches back to Notes.
    await act(async () => {
      root.render(screenElement({ id: "mtg-live-1", openSeq: 2 }));
    });
    await flush();

    const notesTab = Array.from(host.querySelectorAll('button[role="tab"]')).find((b) =>
      b.textContent?.includes("Notes"),
    );
    expect(notesTab?.getAttribute("aria-selected")).toBe("true");
  });

  it("protects explicit nav.open meeting routes across first hydration and defers auto_live while editing notes", async () => {
    let resolveToday: ((value: MeetingsToday) => void) | null = null;
    todayPromiseOverride = new Promise<MeetingsToday>((resolve) => {
      resolveToday = resolve;
    });

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    // Native navigation opens saved meeting m1 before first live hydration finishes.
    await act(async () => {
      window.__resonantPush?.("nav.open", { screen: "meetings", itemId: "m1" });
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting One");

    // First hydration brings an already-active recording mtg-live-1: explicit m1 must stay open.
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One" }),
      recentContinuable: null,
    };
    await act(async () => {
      if (resolveToday) resolveToday(todayState);
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting One");

    // Start editing m1's personal notes.
    const addBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Add notes"),
    );
    await act(async () => {
      if (addBtn instanceof HTMLElement) addBtn.click();
    });
    await flush();
    const editBoxes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    expect(editBoxes).toHaveLength(2);
    await act(async () => {
      setTextareaValue(editBoxes[0], "Draft must survive auto_live");
    });
    await flush();

    // A second live recording starts (both via push snapshot and native auto_live route): must defer cleanly.
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-2", title: "Live Call Two" }),
      recentContinuable: null,
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
      window.__resonantPush?.("nav.open", {
        screen: "meetings",
        itemId: "mtg-live-2",
        reason: "auto_live",
      });
    });
    await flush();

    expect(host.textContent).toContain("Saved Meeting One");
    const stillEditing = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    expect(stillEditing).toHaveLength(2);
    expect(stillEditing[0].value).toBe("Draft must survive auto_live");

    // Once saved, dirty clears and pending live call mtg-live-2 opens automatically.
    const saveBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    await act(async () => {
      if (saveBtn instanceof HTMLElement) saveBtn.click();
    });
    await flush();

    expect(host.textContent).toContain("Live Call Two");
  });

  it("disables editing while save is pending and guards late save completion against meeting switches", async () => {
    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();

    const addBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Add notes"),
    );
    await act(async () => {
      if (addBtn instanceof HTMLElement) addBtn.click();
    });
    await flush();

    const textareas = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    await act(async () => {
      setTextareaValue(textareas[0], "Pending save draft");
    });
    await flush();

    let resolveSave: ((value: MeetingDetail) => void) | null = null;
    updatePromiseOverride = new Promise<MeetingDetail>((resolve) => {
      resolveSave = resolve;
    });

    const saveBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    await act(async () => {
      if (saveBtn instanceof HTMLElement) saveBtn.click();
    });
    await flush();

    // Textareas must stay disabled while `meetings.update` is in flight.
    const disabledBoxes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    expect(disabledBoxes).toHaveLength(2);
    expect(disabledBoxes[0].disabled).toBe(true);
    expect(disabledBoxes[1].disabled).toBe(true);

    // Navigate to m2 before m1's delayed save resolves: m2 remains interactive and unaffected.
    await act(async () => {
      root.render(screenElement({ id: "m2" }));
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting Two");
    expect(host.textContent).toContain("Persisted two");

    // Late resolution for m1 clears m1's draft without clobbering m2's loaded state.
    await act(async () => {
      if (resolveSave) {
        resolveSave(makeDetail({ id: "m1", title: "Saved Meeting One", userNotes: "Pending save draft" }));
      }
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting Two");
    expect(host.textContent).toContain("Persisted two");
    expect(host.textContent).not.toContain("Pending save draft");

    // Returning to m1 shows persisted text cleanly with editor closed.
    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();
    expect(host.textContent).toContain("Pending save draft");
    expect(host.querySelector(".md-notes-edit")).toBeNull();
  });

  it("blocks native auto_live during explicit initial routes and keeps protection past starting without id", async () => {
    let resolveToday: ((value: MeetingsToday) => void) | null = null;
    todayPromiseOverride = new Promise<MeetingsToday>((resolve) => {
      resolveToday = resolve;
    });

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    // Explicit initial saved meeting route arrives before first hydration completes.
    await act(async () => {
      window.__resonantPush?.("nav.open", { screen: "meetings", itemId: "m1" });
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting One");

    // Native auto_live route arriving during explicit initial route must not steal navigation.
    await act(async () => {
      window.__resonantPush?.("nav.open", {
        screen: "meetings",
        itemId: "mtg-live-1",
        reason: "auto_live",
      });
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting One");

    // First hydration has an unresolved starting session (meetingId: null).
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "starting", meetingId: null, title: "Starting..." }),
      recentContinuable: null,
    };
    await act(async () => {
      if (resolveToday) resolveToday(todayState);
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting One");

    // When that initial recording publishes its session ID, explicit m1 must STILL stay open.
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One" }),
      recentContinuable: null,
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting One");

    // Once that initial call finishes and a subsequent new recording starts, auto-open resumes.
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "saved", meetingId: "mtg-live-1", title: "Live Call One" }),
      recentContinuable: null,
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();

    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-2", title: "Live Call Two" }),
      recentContinuable: null,
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();
    expect(host.textContent).toContain("Live Call Two");
  });

  it("re-enables notes and title editors when feed.changed arrives before meetings.update resolves or rejects", async () => {
    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();

    // 1. Notes save: feed.changed arrives mid-flight before resolve.
    const addBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Add notes"),
    );
    await act(async () => {
      if (addBtn instanceof HTMLElement) addBtn.click();
    });
    await flush();

    const firstNotes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    await act(async () => {
      setTextareaValue(firstNotes[0], "Saved during feed refresh");
    });
    await flush();

    let resolveNotes: ((value: MeetingDetail) => void) | null = null;
    updatePromiseOverride = new Promise<MeetingDetail>((resolve) => {
      resolveNotes = resolve;
    });
    const saveNotesBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    await act(async () => {
      if (saveNotesBtn instanceof HTMLElement) saveNotesBtn.click();
    });
    await flush();
    expect(host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit")[0].disabled).toBe(true);

    // Native bridge emits feed.changed while meetings.update is still pending.
    await act(async () => {
      window.__resonantPush?.("feed.changed", null);
    });
    await flush();

    await act(async () => {
      resolveNotes?.(makeDetail({ id: "m1", title: "Saved Meeting One", userNotes: "Saved during feed refresh" }));
    });
    await flush();
    expect(host.textContent).toContain("Saved during feed refresh");
    expect(host.querySelector(".md-notes-edit")).toBeNull();

    // Reopening notes editor must still be enabled (not stuck in busyAction).
    const editAgainBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Edit notes"),
    );
    await act(async () => {
      if (editAgainBtn instanceof HTMLElement) editAgainBtn.click();
    });
    await flush();
    const reopenedNotes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    expect(reopenedNotes).toHaveLength(2);
    expect(reopenedNotes[0].disabled).toBe(false);

    // 2. Notes save: feed.changed arrives mid-flight before rejection.
    await act(async () => {
      setTextareaValue(reopenedNotes[0], "Draft that fails save");
    });
    await flush();
    let rejectNotes: ((reason?: unknown) => void) | null = null;
    updatePromiseOverride = new Promise<MeetingDetail>((_, reject) => {
      rejectNotes = reject;
    });
    const saveNotesBtn2 = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    await act(async () => {
      if (saveNotesBtn2 instanceof HTMLElement) saveNotesBtn2.click();
    });
    await flush();
    await act(async () => {
      window.__resonantPush?.("feed.changed", null);
    });
    await flush();
    await act(async () => {
      rejectNotes?.(new Error("Notes save failed"));
    });
    await flush();
    expect(host.textContent).toContain("Notes save failed");
    expect(host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit")[0].disabled).toBe(false);

    // 3. Title save: feed.changed arrives mid-flight before resolve and before rejection.
    const titleBtn = host.querySelector<HTMLButtonElement>(".md-title-btn");
    await act(async () => {
      titleBtn?.click();
    });
    await flush();
    const titleInput = host.querySelector<HTMLInputElement>(".md-title-edit");
    expect(titleInput).not.toBeNull();
    if (titleInput) {
      await act(async () => {
        setInputValue(titleInput, "Renamed While Refreshing");
      });
      await flush();
      let resolveTitle: ((value: MeetingDetail) => void) | null = null;
      updatePromiseOverride = new Promise<MeetingDetail>((resolve) => {
        resolveTitle = resolve;
      });
      await act(async () => {
        titleInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      });
      await flush();
      await act(async () => {
        window.__resonantPush?.("feed.changed", null);
      });
      await flush();
      await act(async () => {
        resolveTitle?.(makeDetail({ id: "m1", title: "Renamed While Refreshing" }));
      });
      await flush();
      expect(host.textContent).toContain("Renamed While Refreshing");
      expect(host.querySelector(".md-title-edit")).toBeNull();
    }

    const titleBtn2 = host.querySelector<HTMLButtonElement>(".md-title-btn");
    await act(async () => {
      titleBtn2?.click();
    });
    await flush();
    const titleInput2 = host.querySelector<HTMLInputElement>(".md-title-edit");
    expect(titleInput2).not.toBeNull();
    expect(titleInput2?.disabled).toBe(false);
    if (titleInput2) {
      await act(async () => {
        setInputValue(titleInput2, "Failed Rename");
      });
      await flush();
      let rejectTitle: ((reason?: unknown) => void) | null = null;
      updatePromiseOverride = new Promise<MeetingDetail>((_, reject) => {
        rejectTitle = reject;
      });
      await act(async () => {
        titleInput2.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      });
      await flush();
      await act(async () => {
        window.__resonantPush?.("feed.changed", null);
      });
      await flush();
      await act(async () => {
        rejectTitle?.(new Error("Title save failed"));
      });
      await flush();
      expect(host.textContent).toContain("Title save failed");
      expect(host.querySelector<HTMLInputElement>(".md-title-edit")?.disabled).toBe(false);
    }
  });

  it("clears unsaved meeting drafts on permanent deletion and workspace clear", async () => {
    // Stage unsaved note drafts for both m1 and m2.
    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();
    const addBtn1 = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Add notes"),
    );
    await act(async () => {
      if (addBtn1 instanceof HTMLElement) addBtn1.click();
    });
    await flush();
    await act(async () => {
      setTextareaValue(host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit")[0], "Sensitive draft m1");
    });
    await flush();

    await act(async () => {
      root.render(screenElement({ id: "m2" }));
    });
    await flush();
    const addBtn2 = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Edit notes") || b.textContent?.includes("Add notes"),
    );
    await act(async () => {
      if (addBtn2 instanceof HTMLElement) addBtn2.click();
    });
    await flush();
    await act(async () => {
      setTextareaValue(host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit")[0], "Sensitive draft m2");
    });
    await flush();

    expect(getInitialMeetingDraft("m1").editingNotes).toBe(true);
    expect(getInitialMeetingDraft("m2").editingNotes).toBe(true);

    // Deleting m1 permanently clears only m1's draft.
    const itemToDelete: FeedItem = {
      id: "m1",
      kind: "meeting",
      title: "Saved Meeting One",
      text: "",
      date: "2026-12-16T09:00:00Z",
      appName: "Zoom",
      bundleId: null,
      url: null,
      durationSeconds: 300,
      wordCount: 40,
    };
    await act(async () => {
      root.render(
        createElement(DeleteItemDialog, {
          item: itemToDelete,
          onOpenChange: vi.fn(),
          onDeleted: vi.fn(),
        }),
      );
    });
    await flush();
    const deleteConfirmBtn = Array.from(document.body.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Delete meeting"),
    );
    await act(async () => {
      if (deleteConfirmBtn instanceof HTMLElement) deleteConfirmBtn.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "item.delete" && c.params.id === "m1")).toBe(true);
    expect(getInitialMeetingDraft("m1").editingNotes).toBe(false);
    expect(getInitialMeetingDraft("m2").editingNotes).toBe(true);

    // Even if ID m1 returns later, its deleted draft does not reappear.
    details.set("m1", makeDetail({ id: "m1", title: "Fresh Meeting One" }));
    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();
    expect(host.querySelector(".md-notes-edit")).toBeNull();
    expect(host.textContent).not.toContain("Sensitive draft m1");

    // Clearing workspace discards all remaining drafts including m2.
    await act(async () => {
      root.render(
        createElement(PrivacyScreen, {
          s: null,
          onUpdate: vi.fn().mockResolvedValue(undefined),
          onClearedWorkspace: vi.fn(),
        }),
      );
    });
    await flush();
    const clearBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Clear…"),
    );
    await act(async () => {
      if (clearBtn instanceof HTMLElement) clearBtn.click();
    });
    await flush();
    const confirmClearBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Confirm Clear"),
    );
    await act(async () => {
      if (confirmClearBtn instanceof HTMLElement) confirmClearBtn.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "workspace.clear")).toBe(true);
    expect(getInitialMeetingDraft("m2").editingNotes).toBe(false);

    // If m2 later exists again, the cleared draft is not restored.
    details.set("m2", makeDetail({ id: "m2", title: "Fresh Meeting Two", userNotes: "Persisted two" }));
    await act(async () => {
      root.render(screenElement({ id: "m2" }));
    });
    await flush();
    expect(host.querySelector(".md-notes-edit")).toBeNull();
    expect(host.textContent).not.toContain("Sensitive draft m2");
  });

  it("ignores delayed meetings.regenerateNotes completion after automatic live switch", async () => {
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    // Open saved meeting m1 explicitly.
    await act(async () => {
      window.__resonantPush?.("nav.open", { screen: "meetings", itemId: "m1" });
    });
    await flush();
    expect(host.textContent).toContain("Saved Meeting One");

    let resolveRegen: ((value: MeetingDetail) => void) | null = null;
    regeneratePromiseOverride = new Promise<MeetingDetail>((resolve) => {
      resolveRegen = resolve;
    });

    const regenBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Regenerate"),
    );
    expect(regenBtn).not.toBeUndefined();
    await act(async () => {
      if (regenBtn instanceof HTMLElement) regenBtn.click();
    });
    await flush();

    // Live recording starts and auto-opens mtg-live-1 while m1 regeneration is still in flight.
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One" }),
      recentContinuable: null,
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();
    expect(host.textContent).toContain("Live Call One");
    expect(host.textContent).not.toContain("Regenerated notes from m1");

    // Resolve stale regeneration from m1: must NOT overwrite mtg-live-1.
    await act(async () => {
      if (resolveRegen) {
        resolveRegen(
          makeDetail({
            id: "m1",
            title: "Stale Regenerated Meeting One",
            enhancedNotes: "## Overview\n\nRegenerated notes from m1.",
          }),
        );
      }
    });
    await flush();
    expect(host.textContent).toContain("Live Call One");
    expect(host.textContent).not.toContain("Stale Regenerated Meeting One");
    expect(host.textContent).not.toContain("Regenerated notes from m1.");

    // Switching back to m1 leaves clean state without stuck Regenerating button.
    await act(async () => {
      window.__resonantPush?.("nav.open", { screen: "meetings", itemId: "m1" });
    });
    await flush();
    const regenAfter = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Regenerate"),
    );
    expect(regenAfter?.textContent).not.toContain("Regenerating");
  });

  it("disables Continue while personal notes are dirty and requires merge if saved notes change", async () => {
    details.set(
      "m1",
      makeDetail({
        id: "m1",
        title: "Saved Meeting One",
        userNotes: "Before call line.",
      }),
    );

    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();

    const continueBtn = host.querySelector<HTMLButtonElement>(".md-continue");
    expect(continueBtn).not.toBeNull();
    expect(continueBtn?.disabled).toBe(false);

    // Edit personal notes -> Continue becomes disabled immediately.
    const editBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Edit notes"),
    );
    await act(async () => {
      if (editBtn instanceof HTMLElement) editBtn.click();
    });
    await flush();
    const notesBoxes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    await act(async () => {
      setTextareaValue(notesBoxes[0], "Before call line.\nUser pre-call draft.");
    });
    await flush();

    const continueWhenDirty = host.querySelector<HTMLButtonElement>(".md-continue");
    expect(continueWhenDirty?.disabled).toBe(true);
    await act(async () => {
      continueWhenDirty?.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.continue")).toBe(false);

    // Simulate an external continuation modifying m1's persisted userNotes underneath the open draft.
    details.set(
      "m1",
      makeDetail({
        id: "m1",
        title: "Saved Meeting One",
        userNotes: "Before call line.\nNotes recorded during continuation.",
      }),
    );
    await act(async () => {
      window.__resonantPush?.("feed.changed", null);
    });
    await flush();

    const conflictAlert = host.querySelector('[role="alert"]');
    expect(conflictAlert?.textContent).toContain("Merge");
    const blockedSaveBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    expect(blockedSaveBtn?.hasAttribute("disabled")).toBe(true);

    // Merging preserves both continuation notes and earlier user draft, and re-enables saving.
    const mergeBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Merge with latest notes"),
    );
    await act(async () => {
      if (mergeBtn instanceof HTMLElement) mergeBtn.click();
    });
    await flush();

    const mergedBoxes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    expect(mergedBoxes[0].value.split("Before call line.").length - 1).toBe(1);
    expect(mergedBoxes[0].value).toContain("Notes recorded during continuation.");
    expect(mergedBoxes[0].value).toContain("User pre-call draft.");

    const saveBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    expect(saveBtn?.hasAttribute("disabled")).toBe(false);
    await act(async () => {
      if (saveBtn instanceof HTMLElement) saveBtn.click();
    });
    await flush();

    expect(host.textContent).toContain("Notes recorded during continuation.");
    expect(host.textContent).toContain("User pre-call draft.");
  });

  it("flags conflict when saved notes change right after clicking Edit notes before typing", async () => {
    details.set(
      "m1",
      makeDetail({
        id: "m1",
        title: "Saved Meeting One",
        userNotes: "Before call line.",
      }),
    );

    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();

    const editBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Edit notes"),
    );
    await act(async () => {
      if (editBtn instanceof HTMLElement) editBtn.click();
    });
    await flush();

    details.set(
      "m1",
      makeDetail({
        id: "m1",
        title: "Saved Meeting One",
        userNotes: "Before call line.\nAdded externally before any keystroke.",
      }),
    );
    await act(async () => {
      window.__resonantPush?.("feed.changed", null);
    });
    await flush();

    const conflictAlert = host.querySelector('[role="alert"]');
    expect(conflictAlert?.textContent).toContain("Merge");
    const blockedSaveBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    expect(blockedSaveBtn?.hasAttribute("disabled")).toBe(true);
  });

  it("handles atomic backend notesConflict when updates happen before feed.changed", async () => {
    details.set(
      "m1",
      makeDetail({
        id: "m1",
        title: "Saved Meeting One",
        userNotes: "Before call line.",
      }),
    );

    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();

    const editBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Edit notes"),
    );
    await act(async () => {
      if (editBtn instanceof HTMLElement) editBtn.click();
    });
    await flush();

    const notesBoxes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    await act(async () => {
      setTextareaValue(notesBoxes[0], "Before call line.\nUser pre-call draft.");
    });
    await flush();

    // Update persisted notes behind the scenes WITHOUT firing feed.changed first.
    details.set(
      "m1",
      makeDetail({
        id: "m1",
        title: "Saved Meeting One",
        userNotes: "Before call line.\nNotes recorded during continuation.",
      }),
    );

    const saveBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    await act(async () => {
      if (saveBtn instanceof HTMLElement) saveBtn.click();
    });
    await flush();

    const firstUpdateCall = calls.find((c) => c.method === "meetings.update");
    expect(firstUpdateCall?.params.expectedUserNotes).toBe("Before call line.");
    expect(firstUpdateCall?.params.expectedPostMeetingNotes).toBe("");
    // Backend persisted notes remain intact and conflict banner requires merge.
    expect(details.get("m1")?.userNotes).toBe(
      "Before call line.\nNotes recorded during continuation.",
    );
    expect(host.querySelector('[role="alert"]')?.textContent).toContain("Merge");

    const mergeBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Merge with latest notes"),
    );
    await act(async () => {
      if (mergeBtn instanceof HTMLElement) mergeBtn.click();
    });
    await flush();

    const mergedBoxes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    expect(mergedBoxes[0].value.split("Before call line.").length - 1).toBe(1);
    expect(mergedBoxes[0].value).toContain("Notes recorded during continuation.");
    expect(mergedBoxes[0].value).toContain("User pre-call draft.");

    const saveAfterMerge = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    await act(async () => {
      if (saveAfterMerge instanceof HTMLElement) saveAfterMerge.click();
    });
    await flush();

    expect(host.querySelector(".md-notes-edit")).toBeNull();
    expect(details.get("m1")?.userNotes).toContain("Notes recorded during continuation.");
    expect(details.get("m1")?.userNotes).toContain("User pre-call draft.");
  });

  it("resets screen capture spinner when switching to another meeting while capture is pending", async () => {
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One" }),
      recentContinuable: null,
    };
    let resolveCapture:
      | ((val: { ok: boolean; scene: null; error?: string | null }) => void)
      | null = null;
    captureScreenPromiseOverride = new Promise((resolve) => {
      resolveCapture = resolve;
    });

    await act(async () => {
      root.render(screenElement({ id: "mtg-live-1", initialTab: "screens" }));
    });
    await flush();

    const captureBtn1 = Array.from(host.querySelectorAll<HTMLButtonElement>("button")).find((b) =>
      b.textContent?.includes("Capture screen now"),
    );
    expect(captureBtn1).toBeDefined();
    expect(captureBtn1?.disabled).toBe(false);

    await act(async () => {
      captureBtn1?.click();
    });
    await flush();
    expect(host.textContent).toContain("Capturing...");

    // Switch to another active live meeting while capture is still in flight.
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-2", title: "Live Call Two" }),
      recentContinuable: null,
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
      root.render(screenElement({ id: "mtg-live-2", initialTab: "screens" }));
    });
    await flush();

    const captureBtn2 = Array.from(host.querySelectorAll<HTMLButtonElement>("button")).find((b) =>
      b.textContent?.includes("Capture screen now"),
    );
    expect(captureBtn2).toBeDefined();
    expect(captureBtn2?.disabled).toBe(false);

    // Late completion for mtg-live-1 must not pollute or disable mtg-live-2.
    await act(async () => {
      resolveCapture?.({ ok: false, scene: null, error: "Stale capture error" });
    });
    await flush();
    expect(host.textContent).not.toContain("Stale capture error");
    const captureBtn2After = Array.from(host.querySelectorAll<HTMLButtonElement>("button")).find(
      (b) => b.textContent?.includes("Capture screen now"),
    );
    expect(captureBtn2After?.disabled).toBe(false);
  });

  it("merges three-way note edits by lines without discarding opposing edits, duplicating unchanged lines, or restoring deletions", () => {
    expect(mergeNoteField("not approved", "approved", "")).toBe("not approved\n\napproved");
    expect(mergeNoteField("A\nB\nD", "A\nB\nD\nE", "A\nB")).toBe("A\nB\nD\nE");
    expect(mergeNoteField("A\nB\nD\nE", "A\nB\nD", "A\nB")).toBe("A\nB\nD\nE");
    expect(mergeNoteField("A\nServer\nC", "A\nDraft\nC", "A\nC")).toBe("A\nServer\n\nDraft\nC");
    // Independent edits across non-overlapping lines.
    expect(mergeNoteField("A1\nB\nC", "A\nB\nC1", "A\nB\nC")).toBe("A1\nB\nC1");
    // Deletion on either side paired with an independent edit on the other.
    expect(mergeNoteField("B\nC", "A\nB\nC1", "A\nB\nC")).toBe("B\nC1");
    expect(mergeNoteField("A\nB\nC1", "B\nC", "A\nB\nC")).toBe("B\nC1");
    // Adjacent non-overlapping edits merge cleanly without duplicating shared lines.
    expect(mergeNoteField("A1\nB", "A\nB1", "A\nB")).toBe("A1\nB1");
  });

  it("does not get stuck in a conflict loop when another writer updates one field to match the draft", async () => {
    details.set(
      "m1",
      makeDetail({
        id: "m1",
        title: "Saved Meeting One",
        userNotes: "",
        postMeetingNotes: "",
      }),
    );

    await act(async () => {
      root.render(screenElement({ id: "m1" }));
    });
    await flush();

    const addBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Add notes"),
    );
    await act(async () => {
      if (addBtn instanceof HTMLElement) addBtn.click();
    });
    await flush();

    const boxes = host.querySelectorAll<HTMLTextAreaElement>(".md-notes-edit");
    await act(async () => {
      setTextareaValue(boxes[0], "Agreed text");
      setTextareaValue(boxes[1], "Follow up draft");
    });
    await flush();

    // Concurrent writer updates userNotes to match draft verbatim before feed.changed arrives.
    details.set(
      "m1",
      makeDetail({
        id: "m1",
        title: "Saved Meeting One",
        userNotes: "Agreed text",
        postMeetingNotes: "",
      }),
    );

    const firstSave = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    await act(async () => {
      if (firstSave instanceof HTMLElement) firstSave.click();
    });
    await flush();

    // First save returned conflict cleanly; advancing matched base lets second save succeed with no loop.
    expect(details.get("m1")?.postMeetingNotes).toBe("");
    const secondSave = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Save notes"),
    );
    expect(secondSave?.hasAttribute("disabled")).toBe(false);
    await act(async () => {
      if (secondSave instanceof HTMLElement) secondSave.click();
    });
    await flush();

    expect(host.querySelector(".md-notes-edit")).toBeNull();
    expect(details.get("m1")?.userNotes).toBe("Agreed text");
    expect(details.get("m1")?.postMeetingNotes).toBe("Follow up draft");
  });

  it("preserves explicit deletions and merges large 501-line notes without duplication", () => {
    expect(mergeNoteField("A\nB\nC", "", "A\nB")).toBe("C");
    expect(mergeNoteField("", "A\nB\nC", "A\nB")).toBe("C");
    expect(mergeNoteField("A\nB", "", "A\nB")).toBe("");
    expect(mergeNoteField("   ", "C", "")).toBe("C");
    expect(mergeNoteField("A\nX\nB", "", "A\nB")).toBe("X");
    expect(mergeNoteField("", "A\nX\nB", "A\nB")).toBe("X");
    expect(mergeNoteField("A\nX\nB\nC", "C", "A\nB\nC")).toBe("X\nC");
    // Partially overlapping pure deletions apply the union of both deleted intervals.
    expect(mergeNoteField("A\nD\nE", "A\nB\nE", "A\nB\nC\nD\nE")).toBe("A\nE");
    expect(mergeNoteField("A\nB\nE", "A\nD\nE", "A\nB\nC\nD\nE")).toBe("A\nE");
    const deleteVsModify = mergeNoteField("A-edited\nB", "", "A\nB");
    expect(deleteVsModify).toContain("<<<<<<< Saved");
    expect(deleteVsModify).toContain("=======");
    expect(deleteVsModify).toContain(">>>>>>> Draft");

    const baseLines = Array.from({ length: 501 }, (_, i) => `Line ${i + 1}`);
    const serverLines = [...baseLines];
    serverLines[0] = "Line 1 — server updated";
    serverLines[500] = "Line 501 — server updated";
    const draftLines = [...baseLines];
    draftLines[250] = "Line 251 — draft updated";

    const merged = mergeNoteField(
      serverLines.join("\n"),
      draftLines.join("\n"),
      baseLines.join("\n"),
    );
    const mergedLines = merged.split("\n");
    expect(mergedLines).toHaveLength(501);
    expect(mergedLines[0]).toBe("Line 1 — server updated");
    expect(mergedLines[250]).toBe("Line 251 — draft updated");
    expect(mergedLines[500]).toBe("Line 501 — server updated");

    const hugeBase = Array.from({ length: 1200 }, (_, i) => `Orig ${i}`).join("\n");
    const hugeServer = Array.from({ length: 1200 }, (_, i) => `Server ${i}`).join("\n");
    const hugeDraft = Array.from({ length: 1200 }, (_, i) => `Draft ${i}`).join("\n");
    const conflictMerged = mergeNoteField(hugeServer, hugeDraft, hugeBase);
    expect(conflictMerged).toContain("<<<<<<< Saved");
    expect(conflictMerged).toContain("=======");
    expect(conflictMerged).toContain(">>>>>>> Draft");
  });

  it("retains acknowledged live notes across pill reopen before meetings.today refreshes", async () => {
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One", notes: "" }),
      recentContinuable: null,
    };

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    const editorBeforeLeave = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
    expect(editorBeforeLeave).not.toBeNull();
    await act(async () => {
      if (editorBeforeLeave) setTextareaValue(editorBeforeLeave, "Saved live note");
    });
    await flush();

    // Navigating back flushes meetings.notes; keep backend snapshot stale (notes: "") with no meeting.changed push.
    const backBtn = host.querySelector<HTMLButtonElement>("button.scr-back");
    expect(backBtn).not.toBeNull();
    await act(async () => {
      backBtn?.click();
    });
    await flush();
    expect(host.querySelector('textarea[aria-label="Meeting notes"]')).toBeNull();
    expect(
      calls.some((c) => c.method === "meetings.notes" && c.params.text === "Saved live note"),
    ).toBe(true);

    // Reopen recording via top controller pill before any meetings.today refresh runs.
    const pillBtn = host.querySelector<HTMLButtonElement>('button[data-tip="Open recording notes"]');
    expect(pillBtn).not.toBeNull();
    await act(async () => {
      pillBtn?.click();
    });
    await flush();

    const reopenedEditor = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
    expect(reopenedEditor?.value).toBe("Saved live note");

    await act(async () => {
      if (reopenedEditor) setTextareaValue(reopenedEditor, "Saved live note\nFollow-up");
    });
    await act(async () => {
      await notesDraft.flush();
    });
    await flush();
    expect(
      calls.some(
        (c) => c.method === "meetings.notes" && c.params.text === "Saved live note\nFollow-up",
      ),
    ).toBe(true);
  });

  it("ignores delayed native auto_live after user navigates away while allowing auto_live_reopen", async () => {
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One" }),
      recentContinuable: null,
    };

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();
    expect(host.textContent).toContain("Live Call One");
    expect(host.querySelector('textarea[aria-label="Meeting notes"]')).not.toBeNull();

    // User navigates away after initial auto-open.
    const backBtn = host.querySelector<HTMLButtonElement>("button.scr-back");
    expect(backBtn).not.toBeNull();
    await act(async () => {
      backBtn?.click();
    });
    await flush();
    expect(host.querySelector('textarea[aria-label="Meeting notes"]')).toBeNull();

    // Delayed native auto_live for the already-opened session must not snap user back.
    await act(async () => {
      window.__resonantPush?.("nav.open", {
        screen: "meetings",
        itemId: "mtg-live-1",
        reason: "auto_live",
      });
    });
    await flush();
    expect(host.querySelector('textarea[aria-label="Meeting notes"]')).toBeNull();

    // Intentional window reopen (auto_live_reopen) opens the live meeting again.
    await act(async () => {
      window.__resonantPush?.("nav.open", {
        screen: "meetings",
        itemId: "mtg-live-1",
        reason: "auto_live_reopen",
      });
    });
    await flush();
    expect(host.querySelector('textarea[aria-label="Meeting notes"]')).not.toBeNull();
  });

  it("serializes in-flight blur note writes, blocks meetings.stop until acked, and retains overlay across refresh", async () => {
    let activeNotesInFlight = 0;
    let maxConcurrentNotes = 0;
    const resolvers: ((v: { ok: boolean }) => void)[] = [];
    const sentTexts: string[] = [];
    notesHandler = (params) => {
      activeNotesInFlight += 1;
      maxConcurrentNotes = Math.max(maxConcurrentNotes, activeNotesInFlight);
      sentTexts.push(typeof params.text === "string" ? params.text : "");
      return new Promise<{ ok: boolean }>((resolve) => {
        resolvers.push((res) => {
          activeNotesInFlight -= 1;
          resolve(res);
        });
      });
    };

    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One", notes: "" }),
      recentContinuable: null,
    };

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    const editor = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
    expect(editor).not.toBeNull();
    await act(async () => {
      if (editor) {
        editor.focus();
        setTextareaValue(editor, "Blur draft 1");
        editor.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
      }
    });
    await flush();

    // Write #1 is in flight after blur; pending must remain true.
    expect(sentTexts).toEqual(["Blur draft 1"]);
    expect(notesDraft.pending).toBe(true);

    // Mid-flight stale meetings.today refresh must NOT discard optimistic note.
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();
    expect(host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]')?.value).toBe("Blur draft 1");

    // Second edit while write #1 is in flight, followed immediately by clicking Stop.
    await act(async () => {
      const liveEd = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
      if (liveEd) setTextareaValue(liveEd, "Blur draft 2");
    });
    const stopBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.trim() === "Stop",
    );
    expect(stopBtn).toBeDefined();
    await act(async () => {
      if (stopBtn instanceof HTMLElement) stopBtn.click();
    });
    await flush();

    // Stop must NOT fire while write #1 is in flight, and write #2 must wait for write #1.
    expect(calls.some((c) => c.method === "meetings.stop")).toBe(false);
    expect(sentTexts).toEqual(["Blur draft 1"]);

    // Resolve write #1: write #2 starts next, Stop still waits.
    await act(async () => {
      resolvers[0]?.({ ok: true });
    });
    await flush();
    expect(sentTexts).toEqual(["Blur draft 1", "Blur draft 2"]);
    expect(maxConcurrentNotes).toBe(1);
    expect(calls.some((c) => c.method === "meetings.stop")).toBe(false);

    // Resolve write #2: Stop now proceeds strictly after both serialized writes complete.
    await act(async () => {
      resolvers[1]?.({ ok: true });
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.stop")).toBe(true);
    const noteCalls = calls.filter((c) => c.method === "meetings.notes");
    const lastNoteIdx = calls.lastIndexOf(noteCalls[noteCalls.length - 1]);
    const stopIdx = calls.findIndex((c) => c.method === "meetings.stop");
    expect(lastNoteIdx).toBeGreaterThan(-1);
    expect(stopIdx).toBeGreaterThan(lastNoteIdx);
  });

  it("disables note regeneration while a continued meeting is processing", async () => {
    details.set(
      "mtg-live-1",
      makeDetail({
        id: "mtg-live-1",
        title: "Continued Call",
        endedAt: null,
        transcript: "**Alice** (0:05)\nPrior segment transcript.",
        enhancedNotes: "## Notes\nPrior summary",
      }),
    );
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "processing", meetingId: "mtg-live-1", title: "Continued Call" }),
      recentContinuable: null,
    };

    await act(async () => {
      root.render(screenElement({ id: "mtg-live-1" }));
    });
    await flush();

    const regenBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Regenerate"),
    );
    expect(regenBtn).toBeInstanceOf(HTMLButtonElement);
    expect((regenBtn as HTMLButtonElement).disabled).toBe(true);
    const chevBtn = host.querySelector<HTMLButtonElement>('button[aria-label="Choose note template"]');
    expect(chevBtn?.disabled).toBe(true);
    await act(async () => {
      if (regenBtn instanceof HTMLElement) regenBtn.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "meetings.regenerateNotes")).toBe(false);
  });

  it("preserves live note draft on rejected and ok:false writes, blocks Stop, and retries cleanly", async () => {
    let mode: "reject" | "false" | "ok" = "reject";
    notesHandler = async (params) => {
      if (mode === "reject") {
        throw new Error("Live notes save rejected");
      }
      if (mode === "false") {
        return { ok: false };
      }
      if (todayState.live) {
        todayState = {
          ...todayState,
          live: { ...todayState.live, notes: typeof params.text === "string" ? params.text : "" },
        };
      }
      return { ok: true };
    };

    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One", notes: "" }),
      recentContinuable: null,
    };

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    const editor = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
    expect(editor).not.toBeNull();
    await act(async () => {
      if (editor) {
        editor.focus();
        setTextareaValue(editor, "Unsaved decision");
        editor.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
      }
    });
    await flush();

    // Rejected write must leave pending=true, keep alert, and keep draft across stale refresh.
    expect(notesDraft.pending).toBe(true);
    expect(host.querySelector('[role="alert"]')?.textContent).toContain("Live notes save rejected");
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();
    expect(host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]')?.value).toBe("Unsaved decision");

    // Switching backend to return { ok: false } and clicking Stop must NOT stop or lose draft.
    mode = "false";
    const stopBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.trim() === "Stop",
    );
    expect(stopBtn).toBeDefined();
    await act(async () => {
      if (stopBtn instanceof HTMLElement) stopBtn.click();
    });
    await flush();

    expect(calls.some((c) => c.method === "meetings.stop")).toBe(false);
    expect(notesDraft.pending).toBe(true);
    expect(host.querySelector('[role="alert"]')?.textContent).toContain("Couldn't save your live notes");
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();
    expect(host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]')?.value).toBe("Unsaved decision");

    // Once backend recovers, retrying Stop flushes the failed draft first and then calls meetings.stop.
    mode = "ok";
    const retryStopBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.trim() === "Stop",
    );
    await act(async () => {
      if (retryStopBtn instanceof HTMLElement) retryStopBtn.click();
    });
    await flush();

    expect(notesDraft.pending).toBe(false);
    expect(host.querySelector('[role="alert"]')).toBeNull();
    expect(calls.some((c) => c.method === "meetings.stop")).toBe(true);
    const noteCalls = calls.filter((c) => c.method === "meetings.notes");
    const lastNoteIdx = calls.lastIndexOf(noteCalls[noteCalls.length - 1]);
    const stopIdx = calls.findIndex((c) => c.method === "meetings.stop");
    expect(stopIdx).toBeGreaterThan(lastNoteIdx);
  });

  it("disables live notes editor while stopping and drains newly debounced writes before meetings.stop", async () => {
    const resolvers: ((v: { ok: boolean }) => void)[] = [];
    const sentTexts: string[] = [];
    notesHandler = (params) => {
      sentTexts.push(typeof params.text === "string" ? params.text : "");
      return new Promise<{ ok: boolean }>((resolve) => {
        resolvers.push(resolve);
      });
    };

    const startedAt = "2026-12-01T10:00:00Z";
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-live-1", title: "Live Call One", startedAt, notes: "" }),
      recentContinuable: null,
    };

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    const editor = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
    expect(editor).not.toBeNull();
    await act(async () => {
      if (editor) {
        editor.focus();
        setTextareaValue(editor, "Draft rev 1");
        editor.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
      }
    });
    await flush();
    expect(sentTexts).toEqual(["Draft rev 1"]);

    const stopBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.trim() === "Stop",
    );
    await act(async () => {
      if (stopBtn instanceof HTMLElement) stopBtn.click();
    });
    await flush();

    // Editor is disabled while Stop awaits flush.
    expect(host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]')?.disabled).toBe(true);
    expect(calls.some((c) => c.method === "meetings.stop")).toBe(false);

    // Even if a debounced draft arrives mid-flight while rev 1 is still unacked, flush drains it before stopping.
    await act(async () => {
      notesDraft.set("Draft rev 2", startedAt);
    });
    await act(async () => {
      resolvers[0]?.({ ok: true });
    });
    await flush();
    expect(sentTexts).toEqual(["Draft rev 1", "Draft rev 2"]);
    expect(calls.some((c) => c.method === "meetings.stop")).toBe(false);

    await act(async () => {
      resolvers[1]?.({ ok: true });
    });
    await flush();
    expect(notesDraft.pending).toBe(false);
    expect(calls.some((c) => c.method === "meetings.stop")).toBe(true);
  });

  it("scopes failed live-note retries to the recording session so a failed prior draft never blocks stopping the next recording", async () => {
    const sentNotePayloads: { text: string; session: string | null }[] = [];
    notesHandler = async (params) => {
      const text = typeof params.text === "string" ? params.text : "";
      const session = typeof params.session === "string" ? params.session : null;
      sentNotePayloads.push({ text, session });
      if (session === "2026-12-01T10:00:00Z") {
        return { ok: false };
      }
      return { ok: true };
    };

    const sessionA = "2026-12-01T10:00:00Z";
    const sessionB = "2026-12-01T11:00:00Z";
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-a", title: "Call A", startedAt: sessionA, notes: "" }),
      recentContinuable: null,
    };

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await flush();

    // Fail saving a note during Recording A.
    const edA = host.querySelector<HTMLTextAreaElement>('textarea[aria-label="Meeting notes"]');
    expect(edA).not.toBeNull();
    await act(async () => {
      if (edA) {
        edA.focus();
        setTextareaValue(edA, "Draft from ended call A");
        edA.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
      }
    });
    await flush();
    expect(sentNotePayloads).toEqual([{ text: "Draft from ended call A", session: sessionA }]);
    expect(notesDraft.pending).toBe(true);

    // Call A ends externally and Call B starts; stopping Call B must NOT retry A's draft
    // and must retain A's unsaved draft separately for recovery.
    sentNotePayloads.length = 0;
    todayState = {
      calendarAccess: true,
      events: [],
      live: makeLive({ phase: "recording", meetingId: "mtg-b", title: "Call B", startedAt: sessionB, notes: "" }),
      recentContinuable: null,
    };
    await act(async () => {
      window.__resonantPush?.("meeting.changed", null);
    });
    await flush();

    const stopBtnB = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.trim() === "Stop",
    );
    expect(stopBtnB).toBeDefined();
    await act(async () => {
      if (stopBtnB instanceof HTMLElement) stopBtnB.click();
    });
    await flush();

    expect(sentNotePayloads).toEqual([]);
    expect(calls.some((c) => c.method === "meetings.stop")).toBe(true);
    expect(notesDraft.orphanedDrafts()).toEqual([
      expect.objectContaining({ text: "Draft from ended call A", session: sessionA }),
    ]);
  });
});
