// @vitest-environment jsdom
import { createElement, useRef } from "react";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { AIStatus, FullSettings, MeetingsToday } from "../bridge";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

function setDocumentHidden(hidden: boolean) {
  Object.defineProperty(document, "hidden", {
    configurable: true,
    get: () => hidden,
  });
}

function setSurfaceHidden(hidden: boolean) {
  if (hidden) {
    document.documentElement.setAttribute("data-surface-hidden", "1");
  } else {
    document.documentElement.removeAttribute("data-surface-hidden");
  }
  window.dispatchEvent(new CustomEvent("resonant:visibility", { detail: { visible: !hidden } }));
}

function makeFullSettings(overrides: Partial<FullSettings> = {}): FullSettings {
  return {
    showInDock: true,
    launchAtLogin: false,
    betaUpdates: false,
    dictationAtBottom: true,
    analyticsEnabled: false,
    hipaaMode: false,
    liveFieldStreamingEnabled: false,
    labsAllIndicatorsEnabled: false,
    glassOnlyIndicators: true,
    extendedTelemetryEnabled: false,
    dictationIndicatorStyle: "bottomPill",
    bottomPillLayout: "glass",
    meetingIndicatorStyle: "screenEdge",
    glassPillClearGlass: false,
    availableMics: [],
    templates: [],
    ...overrides,
  } as FullSettings;
}

describe("visibility.ts", () => {
  afterEach(() => {
    document.documentElement.removeAttribute("data-surface-hidden");
    setDocumentHidden(false);
    vi.restoreAllMocks();
  });

  it("tracks data-surface-hidden, resonant:visibility events, and document visibilitychange", async () => {
    const { isSurfaceVisible, useSurfaceVisible } = await import("../visibility");

    document.documentElement.removeAttribute("data-surface-hidden");
    setDocumentHidden(false);
    expect(isSurfaceVisible()).toBe(true);

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);
    const seen: boolean[] = [];

    function Probe() {
      const visible = useSurfaceVisible();
      seen.push(visible);
      return createElement("div", { "data-visible": String(visible) });
    }

    try {
      await act(async () => {
        root.render(createElement(Probe));
      });
      expect(seen[seen.length - 1]).toBe(true);

      await act(async () => {
        setSurfaceHidden(true);
      });
      expect(isSurfaceVisible()).toBe(false);
      expect(seen[seen.length - 1]).toBe(false);

      await act(async () => {
        setSurfaceHidden(false);
      });
      expect(isSurfaceVisible()).toBe(true);
      expect(seen[seen.length - 1]).toBe(true);

      await act(async () => {
        setDocumentHidden(true);
        document.dispatchEvent(new Event("visibilitychange"));
      });
      expect(isSurfaceVisible()).toBe(false);
      expect(seen[seen.length - 1]).toBe(false);
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });
});

describe("MeetingsProvider visibility & now-tick isolation", () => {
  beforeEach(() => {
    vi.useFakeTimers();
    document.documentElement.removeAttribute("data-surface-hidden");
    setDocumentHidden(false);
  });

  afterEach(() => {
    vi.useRealTimers();
    delete window.webkit;
    document.documentElement.removeAttribute("data-surface-hidden");
    setDocumentHidden(false);
    vi.restoreAllMocks();
  });

  it("isolates useMeetings() subscribers from useMeetingsNow() ticks and pauses polling while hidden", async () => {
    vi.resetModules();
    const todayState: MeetingsToday = {
      calendarAccess: true,
      events: [],
      live: {
        phase: "recording",
        meetingId: "m-vis",
        title: "Standup",
        appName: "Zoom",
        startedAt: new Date(Date.now() - 10_000).toISOString(),
        status: "Recording locally",
        micName: "Built-in",
        systemAudio: true,
        paused: false,
        activeSeconds: 10,
        clockStartedAt: new Date(Date.now() - 10_000).toISOString(),
        eventId: null,
        mics: [],
        micUid: null,
        activeMicUid: null,
        aiEngineId: "local",
        aiEngineLabel: "Local",
      },
    };

    const calls: string[] = [];
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (msg: { method: string }) => {
            calls.push(msg.method);
            if (msg.method === "meetings.today") return JSON.stringify(todayState);
            return JSON.stringify({ ok: true });
          }),
        },
      },
    };

    const { MeetingsProvider, useMeetings, useMeetingsNow } = await import("../meetings");

    let meetingsRenderCount = 0;
    let nowRenderCount = 0;
    let latestNow = 0;

    function MeetingsOnlyConsumer() {
      const m = useMeetings();
      const settled = useRef(false);
      if (m.data) {
        if (!settled.current) settled.current = true;
        else meetingsRenderCount += 1;
      }
      return createElement("div", null, m.data?.live?.title ?? "idle");
    }

    function NowOnlyConsumer() {
      const now = useMeetingsNow();
      nowRenderCount += 1;
      latestNow = now;
      return createElement("div", null, String(now));
    }

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);

    try {
      await act(async () => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(MeetingsOnlyConsumer),
            createElement(NowOnlyConsumer),
          ),
        );
      });
      await act(async () => {
        await Promise.resolve();
      });

      const initialMeetingsCalls = calls.filter((m) => m === "meetings.today").length;
      expect(initialMeetingsCalls).toBe(1);

      const baselineMeetingsRenders = meetingsRenderCount;
      const baselineNowRenders = nowRenderCount;
      const baselineNow = latestNow;

      // Advance 3 seconds while visible: useMeetingsNow ticks, useMeetings stays completely flat.
      await act(async () => {
        vi.advanceTimersByTime(3_000);
      });
      expect(nowRenderCount).toBeGreaterThan(baselineNowRenders);
      expect(latestNow).toBeGreaterThan(baselineNow);
      expect(meetingsRenderCount).toBe(baselineMeetingsRenders);

      // Hide surface: both 1s clock ticks and 60s periodic meetings.today polling must pause.
      await act(async () => {
        setSurfaceHidden(true);
      });
      const hiddenNowRenders = nowRenderCount;
      const hiddenMeetingsCalls = calls.filter((m) => m === "meetings.today").length;

      await act(async () => {
        vi.advanceTimersByTime(65_000);
      });
      expect(nowRenderCount).toBe(hiddenNowRenders);
      expect(calls.filter((m) => m === "meetings.today").length).toBe(hiddenMeetingsCalls);

      // Restore visibility: clock ticks resume cleanly.
      await act(async () => {
        setSurfaceHidden(false);
      });
      const resumedNowRenders = nowRenderCount;
      await act(async () => {
        vi.advanceTimersByTime(2_000);
      });
      expect(nowRenderCount).toBeGreaterThan(resumedNowRenders);
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });
});

describe("settingsCache.ts", () => {
  afterEach(() => {
    delete window.webkit;
    vi.restoreAllMocks();
  });

  it("deduplicates concurrent fetches, respects TTL and force/invalidate, and resets on transport swap", async () => {
    vi.resetModules();

    let count = 0;
    const pending: { resolve: ((v: string) => void) | null } = { resolve: null };
    const transportA = vi.fn(
      () =>
        new Promise<string>((resolve) => {
          count += 1;
          pending.resolve = resolve;
        }),
    );
    window.webkit = { messageHandlers: { resonant: { postMessage: transportA } } };

    const { fetchFullSettings, invalidateFullSettingsCache } = await import("../settingsCache");

    const p1 = fetchFullSettings();
    const p2 = fetchFullSettings();
    expect(transportA).toHaveBeenCalledTimes(1);

    pending.resolve?.(JSON.stringify(makeFullSettings({ showInDock: true })));
    const [r1, r2] = await Promise.all([p1, p2]);
    expect(r1.showInDock).toBe(true);
    expect(r2.showInDock).toBe(true);

    // Cached hit within maxAgeMs makes no extra bridge call.
    const r3 = await fetchFullSettings({ maxAgeMs: 5_000 });
    expect(r3.showInDock).toBe(true);
    expect(transportA).toHaveBeenCalledTimes(1);

    // Force bypasses fresh cache.
    const pForce = fetchFullSettings({ force: true });
    expect(transportA).toHaveBeenCalledTimes(2);
    pending.resolve?.(JSON.stringify(makeFullSettings({ showInDock: false })));
    expect((await pForce).showInDock).toBe(false);

    // Invalidating clears cache.
    invalidateFullSettingsCache();
    const pAfterInv = fetchFullSettings();
    expect(transportA).toHaveBeenCalledTimes(3);
    pending.resolve?.(JSON.stringify(makeFullSettings({ showInDock: true })));
    expect((await pAfterInv).showInDock).toBe(true);

    // Transport swap automatically resets cache even within maxAgeMs.
    const transportB = vi.fn(async () => JSON.stringify(makeFullSettings({ betaUpdates: true })));
    window.webkit = { messageHandlers: { resonant: { postMessage: transportB } } };
    const rTransportB = await fetchFullSettings({ maxAgeMs: 60_000 });
    expect(transportB).toHaveBeenCalledTimes(1);
    expect(rTransportB.betaUpdates).toBe(true);
    expect(count).toBe(3);
  });
});

describe("MeetingsSettings localSync status copy", () => {
  afterEach(() => {
    delete window.webkit;
    vi.restoreAllMocks();
  });

  it("shows 'Ready to pair' instead of 'Starting…' when enabled without paired devices", async () => {
    vi.resetModules();
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (msg: { method: string }) => {
            switch (msg.method) {
              case "settings.full":
                return JSON.stringify(makeFullSettings());
              case "localSync.status":
                return JSON.stringify({
                  enabled: true,
                  isRunning: false,
                  serviceName: "Resonant Mac",
                  listeningPort: 0,
                  pairedDevices: [],
                  activePairing: null,
                  lastSyncedAt: null,
                  lastSummary: null,
                  lastError: null,
                  pendingTranscriptions: 0,
                  isTranscribingMobileAudio: false,
                });
              case "voice.status":
                return JSON.stringify({
                  hasVoiceProfile: false,
                  isRecording: false,
                  isSaving: false,
                  level: 0,
                  elapsed: 0,
                  progress: 0,
                  canStopAndSave: false,
                  minimumDuration: 10,
                  errorMessage: null,
                  voiceprintCount: 0,
                  isVaultCorrupt: false,
                  learningEnabled: true,
                  saveAudioEnabled: true,
                  speakerModelReady: true,
                  selectedInputDeviceAvailable: true,
                });
              case "appleNotes.status":
                return JSON.stringify({
                  enabled: false,
                  folderName: "Resonant Meetings",
                  accountName: "",
                  includeTranscript: false,
                  availableAccounts: [],
                  permissionStatus: "authorized",
                  isSyncing: false,
                  progressCompleted: 0,
                  progressTotal: 0,
                  syncedCount: 0,
                  totalCount: 0,
                  lastSyncedAt: null,
                  lastSummary: null,
                  lastError: null,
                });
              case "calendar.state":
                return JSON.stringify({ status: "authorized", eventsToday: 0, accounts: [] });
              case "voice.mergeSuggestions":
                return JSON.stringify({ suggestions: [], voiceprints: [], contactsAuthorized: false });
              case "templates.list":
              case "meetings.recipes":
              case "webhooks.deliveries":
                return JSON.stringify([]);
              default:
                return JSON.stringify({ ok: true });
            }
          }),
        },
      },
    };

    const { MeetingsSettings } = await import("../screens/settings/Meetings");
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);

    try {
      await act(async () => {
        root.render(createElement(MeetingsSettings));
      });
      await act(async () => {
        await new Promise((r) => setTimeout(r, 0));
      });
      expect(host.textContent).toContain("Ready to pair");
      expect(host.textContent).not.toContain("Starting…");
      expect(host.textContent).not.toContain("Starting the local sync listener");
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });
});

describe("Round 1 review regressions", () => {
  afterEach(() => {
    document.documentElement.removeAttribute("data-surface-hidden");
    setDocumentHidden(false);
    vi.restoreAllMocks();
  });

  it("useMicTest resets testing and level when surface becomes hidden", async () => {
    const { createElement: h, useEffect } = await import("react");
    vi.resetModules();
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async () => JSON.stringify({ ok: true })),
        },
      },
    };
    const { useMicTest } = await import("../screens/settings/shared");

    const apiRef: { current: ReturnType<typeof useMicTest> | null } = { current: null };
    function Harness() {
      const mic = useMicTest(() => undefined);
      useEffect(() => {
        apiRef.current = mic;
      });
      return null;
    }

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);
    try {
      await act(async () => {
        root.render(h(Harness));
      });
      await act(async () => {
        apiRef.current?.start();
        await Promise.resolve();
      });
      await act(async () => {
        window.__resonantPush?.("mic.testLevel", { level: 0.72, status: "active" });
      });
      expect(apiRef.current?.testing).toBe(true);
      expect(apiRef.current?.level).toEqual({ level: 0.72, status: "active" });

      await act(async () => {
        setSurfaceHidden(true);
      });
      expect(apiRef.current?.testing).toBe(false);
      expect(apiRef.current?.level).toBeNull();
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });

  it("createBridgeCache ignores stale pre-invalidation and pre-force responses resolving later", async () => {
    vi.resetModules();
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async () => "{}"),
        },
      },
    };
    const { createBridgeCache } = await import("../bridgeCache");
    const cache = createBridgeCache<string>(5_000);

    let resolveStale!: (v: string) => void;
    const stalePromise = new Promise<string>((r) => {
      resolveStale = r;
    });
    const req1 = cache.fetch(false, () => stalePromise);

    // Case A: prime() supersedes in-flight request before it settles.
    cache.prime("fresh-primed");
    resolveStale("stale-value");
    await expect(req1).resolves.toBe("stale-value");
    await expect(cache.fetch(false, async () => "should-not-run")).resolves.toBe("fresh-primed");

    // Case B: force fetch supersedes older unforced request resolving out of order.
    let resolveOld!: (v: string) => void;
    let resolveNew!: (v: string) => void;
    cache.invalidate();
    const oldP = cache.fetch(false, () => new Promise<string>((r) => { resolveOld = r; }));
    const newP = cache.fetch(true, () => new Promise<string>((r) => { resolveNew = r; }));

    resolveNew("newer-forced");
    await expect(newP).resolves.toBe("newer-forced");
    resolveOld("older-unforced");
    await expect(oldP).resolves.toBe("older-unforced");
    await expect(cache.fetch(false, async () => "should-not-run")).resolves.toBe("newer-forced");
  });

  it("AIProcessingScreen sends forceRefresh: true only on explicit refresh and retry, and AIStatusPill passes it when forced", async () => {
    vi.resetModules();
    const calls: Array<{ method: string; params: unknown }> = [];
    let failFirstAIStatus = true;
    const aiStatusPayload: AIStatus = {
      mode: "local_ai",
      dictationCleanupEnabled: true,
      useCLIInAuto: false,
      appleIntelligence: { available: false, reason: null },
      byok: { provider: "openai", model: "gpt-4o-mini", defaultModel: "gpt-4o-mini", baseUrl: "", hasKey: false },
      localAI: { preset: "ollama", endpointUrl: "http://localhost:11434", model: "llama3.2", hasKey: false, reachable: true, detectedModels: ["llama3.2"] },
      cli: { preferred: "claude", detected: [] },
      resolvedDictation: { engineId: "local_ai", label: "Local AI", detail: "llama3.2" },
      resolvedMeetings: { engineId: "local_ai", label: "Local AI", detail: "llama3.2" },
    };

    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (msg: { method: string; params: unknown }) => {
            calls.push(msg);
            if (msg.method === "ai.status") {
              if (failFirstAIStatus) {
                failFirstAIStatus = false;
                throw new Error("Offline");
              }
              return JSON.stringify(aiStatusPayload);
            }
            if (msg.method === "commands.targets" || msg.method === "commands.webhooks.list") {
              return JSON.stringify([]);
            }
            if (msg.method === "commands.pairing.pending") {
              return JSON.stringify({ active: false });
            }
            return JSON.stringify({ ok: true });
          }),
        },
      },
    };

    const { AIProcessingScreen } = await import("../screens/AIProcessing");
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);

    try {
      await act(async () => {
        root.render(createElement(AIProcessingScreen));
      });
      await act(async () => {
        await new Promise((r) => setTimeout(r, 0));
      });

      const retryBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent?.trim() === "Retry");
      expect(retryBtn).toBeTruthy();
      await act(async () => {
        retryBtn?.click();
        await new Promise((r) => setTimeout(r, 0));
      });

      const refreshBtn = host.querySelector('button[aria-label="Refresh models"]');
      expect(refreshBtn).toBeTruthy();
      await act(async () => {
        refreshBtn?.dispatchEvent(new MouseEvent("click", { bubbles: true }));
        await new Promise((r) => setTimeout(r, 0));
      });

      const statusCalls = calls.filter((c) => c.method === "ai.status");
      expect(statusCalls.map((c) => c.params)).toEqual([
        null,
        { forceRefresh: true },
        { forceRefresh: true },
      ]);

      // Forced AIStatusPill / useAIStatus refresh also forwards forceRefresh: true.
      const { useAIStatus } = await import("../components/AIStatusPill");
      const { useEffect } = await import("react");
      const pillApiRef: { current: ReturnType<typeof useAIStatus> | null } = { current: null };
      function PillHarness() {
        const api = useAIStatus(true);
        useEffect(() => { pillApiRef.current = api; });
        return null;
      }
      await act(async () => {
        root.render(createElement(PillHarness));
        await new Promise((r) => setTimeout(r, 0));
      });
      await act(async () => {
        await pillApiRef.current?.refresh();
      });
      const pillForcedCall = calls.filter((c) => c.method === "ai.status").at(-1);
      expect(pillForcedCall?.params).toEqual({ forceRefresh: true });
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });
});

describe("CheckMySetup visibility cancellation", () => {
  afterEach(() => {
    vi.useRealTimers();
    document.documentElement.classList.remove("platform-win");
    document.documentElement.removeAttribute("data-surface-hidden");
    setDocumentHidden(false);
    vi.restoreAllMocks();
  });

  function setupGeneralBridge(opts?: { deferMicStart?: () => Promise<{ ok: boolean }> }) {
    const calls: Array<{ method: string; params: unknown }> = [];
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: async (msg: { method: string; params: unknown }) => {
            calls.push({ method: msg.method, params: msg.params });
            if (msg.method === "settings.getFull") return JSON.stringify(makeFullSettings());
            if (msg.method === "app.updateState") {
              return JSON.stringify({ version: "0.1.113", available: false, canRelaunch: false });
            }
            if (msg.method === "mic.testStart" && opts?.deferMicStart) {
              return JSON.stringify(await opts.deferMicStart());
            }
            return JSON.stringify({ ok: true });
          },
        },
      },
    };
    return calls;
  }

  async function renderGeneralCheckButton() {
    vi.resetModules();
    const { GeneralSettings } = await import("../screens/settings/General");
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);
    await act(async () => {
      root.render(createElement(GeneralSettings, { onOpenImport: () => {}, onNavigate: () => {} }));
      await Promise.resolve();
      await Promise.resolve();
    });
    const row = Array.from(host.querySelectorAll(".set")).find((el) =>
      el.textContent?.includes("Microphone and auto-paste"),
    );
    const checkBtn = row?.querySelector("button");
    expect(checkBtn).toBeInstanceOf(HTMLButtonElement);
    return { host, root, checkBtn: checkBtn as HTMLButtonElement };
  }

  it("cancels Check my setup on Windows when the window hides instead of reporting no signal", async () => {
    vi.useFakeTimers();
    document.documentElement.classList.add("platform-win");
    const calls = setupGeneralBridge();
    const { host, root, checkBtn } = await renderGeneralCheckButton();
    try {
      await act(async () => {
        checkBtn.click();
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(calls.some((c) => c.method === "mic.testStart")).toBe(true);
      expect(host.textContent).toContain("Listening");

      await act(async () => {
        setSurfaceHidden(true);
        await Promise.resolve();
      });
      expect(calls.some((c) => c.method === "mic.testStop")).toBe(true);
      expect(checkBtn.disabled).toBe(false);
      expect(host.textContent).not.toContain("Listening");
      expect(host.textContent).toContain("Check stopped when the window was minimized");
      expect(checkBtn.textContent).toBe("Check again");

      await act(async () => {
        await vi.advanceTimersByTimeAsync(3000);
      });
      expect(host.textContent).not.toContain("No sound yet");
      expect(calls.some((c) => c.method === "diagnostics.pasteTest")).toBe(false);
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });

  it("cancels cleanly on Windows when minimized while mic.testStart is still pending", async () => {
    vi.useFakeTimers();
    document.documentElement.classList.add("platform-win");
    let resolveMicStart!: (v: { ok: boolean }) => void;
    const calls = setupGeneralBridge({
      deferMicStart: () => new Promise<{ ok: boolean }>((r) => { resolveMicStart = r; }),
    });
    const { host, root, checkBtn } = await renderGeneralCheckButton();
    try {
      await act(async () => {
        checkBtn.click();
        await Promise.resolve();
      });
      expect(host.textContent).toContain("Listening");

      await act(async () => {
        setSurfaceHidden(true);
        await Promise.resolve();
      });
      await act(async () => {
        resolveMicStart({ ok: true });
        await Promise.resolve();
        await Promise.resolve();
      });
      await act(async () => {
        await vi.advanceTimersByTimeAsync(3000);
      });
      expect(calls.some((c) => c.method === "mic.testStop")).toBe(true);
      expect(calls.some((c) => c.method === "diagnostics.pasteTest")).toBe(false);
      expect(host.textContent).not.toContain("No sound yet");
      expect(checkBtn.disabled).toBe(false);
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });

  it("keeps existing non-Windows Check my setup flow unchanged when surface hides", async () => {
    vi.useFakeTimers();
    const calls = setupGeneralBridge();
    const { host, root, checkBtn } = await renderGeneralCheckButton();
    try {
      await act(async () => {
        checkBtn.click();
        await Promise.resolve();
        await Promise.resolve();
      });
      await act(async () => {
        setSurfaceHidden(true);
        await vi.advanceTimersByTimeAsync(3000);
        await Promise.resolve();
      });
      expect(calls.some((c) => c.method === "mic.testStop")).toBe(true);
      expect(calls.some((c) => c.method === "diagnostics.pasteTest")).toBe(true);
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });

  it("ignores stale Check my setup completion from an earlier run after minimize/restore/restart", async () => {
    vi.useFakeTimers();
    document.documentElement.classList.add("platform-win");
    const startResolvers: Array<(v: { ok: boolean }) => void> = [];
    const calls = setupGeneralBridge({
      deferMicStart: () => new Promise<{ ok: boolean }>((r) => { startResolvers.push(r); }),
    });
    const { host, root, checkBtn } = await renderGeneralCheckButton();
    try {
      // Run #1 starts, then window hides while mic.testStart is still pending.
      await act(async () => {
        checkBtn.click();
        await Promise.resolve();
      });
      await act(async () => {
        setSurfaceHidden(true);
        await Promise.resolve();
      });
      expect(checkBtn.disabled).toBe(false);

      // Restore and immediately start Run #2 before Run #1's mic.testStart resolves.
      await act(async () => {
        setSurfaceHidden(false);
        await Promise.resolve();
      });
      await act(async () => {
        checkBtn.click();
        await Promise.resolve();
      });
      expect(startResolvers.length).toBe(2);

      // Resolve stale Run #1 first — it must not schedule a duplicate timer or stop Run #2.
      await act(async () => {
        startResolvers[0]?.({ ok: true });
        await Promise.resolve();
        await Promise.resolve();
      });
      const stopsBeforeTimer = calls.filter((c) => c.method === "mic.testStop").length;
      await act(async () => {
        await vi.advanceTimersByTimeAsync(2000);
      });
      // Resolve Run #2 right away; advancing full window runs only Run #2's pasteTest once.
      await act(async () => {
        startResolvers[1]?.({ ok: true });
        await Promise.resolve();
      });
      expect(calls.filter((c) => c.method === "mic.testStop").length).toBe(stopsBeforeTimer);
      expect(host.textContent).toContain("Listening");

      await act(async () => {
        await vi.advanceTimersByTimeAsync(2500);
        await Promise.resolve();
      });
      expect(calls.filter((c) => c.method === "diagnostics.pasteTest").length).toBe(1);
    } finally {
      act(() => root.unmount());
      host.remove();
    }
  });

  it("ignores stale mic.testStart fulfillment or rejection after unmount without calling mic.testStop again", async () => {
    vi.useFakeTimers();
    document.documentElement.classList.add("platform-win");
    for (const shouldReject of [false, true]) {
      let resolveMic!: (v: { ok: boolean }) => void;
      let rejectMic!: (err: Error) => void;
      const calls = setupGeneralBridge({
        deferMicStart: () =>
          new Promise<{ ok: boolean }>((resolve, reject) => {
            resolveMic = resolve;
            rejectMic = reject;
          }),
      });
      const { host, root, checkBtn } = await renderGeneralCheckButton();
      await act(async () => {
        checkBtn.click();
        await Promise.resolve();
      });
      act(() => root.unmount());
      host.remove();
      const stopsOnUnmount = calls.filter((c) => c.method === "mic.testStop").length;

      await act(async () => {
        if (shouldReject) {
          rejectMic(new Error("late failure"));
        } else {
          resolveMic({ ok: true });
        }
        await Promise.resolve();
        await Promise.resolve();
        await vi.advanceTimersByTimeAsync(3000);
      });
      expect(calls.filter((c) => c.method === "mic.testStop").length).toBe(stopsOnUnmount);
      expect(calls.filter((c) => c.method === "diagnostics.pasteTest").length).toBe(0);
    }
  });
});
