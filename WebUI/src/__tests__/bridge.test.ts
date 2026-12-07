import { afterEach, describe, expect, it, vi } from "vitest";
import type { PushEvent } from "../bridge";

type PostMessage = (body: unknown) => Promise<unknown>;

/** A fresh copy of bridge.ts, so `isNative` and the push listeners reset per test. */
async function loadBridge() {
  vi.resetModules();
  return import("../bridge");
}

function installNative(postMessage: PostMessage) {
  window.webkit = { messageHandlers: { resonant: { postMessage } } };
}

afterEach(() => {
  delete window.webkit;
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
});

describe("call() with the native bridge", () => {
  it("posts {method, params} and parses a JSON string reply", async () => {
    const postMessage = vi.fn<PostMessage>().mockResolvedValue(JSON.stringify({ ok: true }));
    installNative(postMessage);
    const { call, isNative } = await loadBridge();

    expect(isNative).toBe(true);
    await expect(call("item.copy", { id: "a1" })).resolves.toEqual({ ok: true });
    expect(postMessage).toHaveBeenCalledWith({ method: "item.copy", params: { id: "a1" } });
  });

  it("sends params null for methods without params", async () => {
    const postMessage = vi.fn<PostMessage>().mockResolvedValue('{"ok":true}');
    installNative(postMessage);
    const { call } = await loadBridge();

    await call("app.ready");
    expect(postMessage).toHaveBeenCalledWith({ method: "app.ready", params: null });
  });

  it("passes an already-decoded object reply through", async () => {
    const reply = { showInDock: true, launchAtLogin: false, betaUpdates: false, dictationAtBottom: true };
    installNative(vi.fn<PostMessage>().mockResolvedValue(reply));
    const { call } = await loadBridge();

    await expect(call("settings.get")).resolves.toEqual(reply);
  });

  it("rejects with the error Swift replies with", async () => {
    installNative(vi.fn<PostMessage>().mockRejectedValue(new Error("Bridge unavailable")));
    const { call } = await loadBridge();

    await expect(call("home.snapshot")).rejects.toThrow("Bridge unavailable");
  });

  it("rejects on a reply that isn't JSON", async () => {
    installNative(vi.fn<PostMessage>().mockResolvedValue("not json"));
    const { call } = await loadBridge();

    await expect(call("home.snapshot")).rejects.toThrow(SyntaxError);
  });
});

describe("call() without the native bridge", () => {
  it("throws outside dev instead of serving mock data", async () => {
    vi.stubEnv("DEV", false);
    const { call, isNative } = await loadBridge();

    expect(isNative).toBe(false);
    await expect(call("home.snapshot")).rejects.toThrow("Resonant native bridge unavailable");
  });

  it("loads the mock bridge in dev", async () => {
    vi.stubEnv("DEV", true);
    const { call } = await loadBridge();

    const settings = await call("settings.get");
    expect(settings).toEqual(expect.objectContaining({ showInDock: expect.any(Boolean) }));
  });

  it("exposes liveFieldStreamingEnabled defaulting to false and updates via settings.update", async () => {
    vi.stubEnv("DEV", true);
    const { call } = await loadBridge();

    const initial = await call("settings.full");
    expect(initial.liveFieldStreamingEnabled).toBe(false);

    const updated = await call("settings.update", { patch: { liveFieldStreamingEnabled: true } });
    expect(updated.liveFieldStreamingEnabled).toBe(true);
    expect(updated.extendedTelemetryEnabled).toBe(true);
  });

  it("gates other indicators behind labsAllIndicatorsEnabled and couples Labs with extendedTelemetryEnabled", async () => {
    vi.stubEnv("DEV", true);
    const { call } = await loadBridge();

    const initial = await call("settings.full");
    expect(initial.labsAllIndicatorsEnabled).toBe(false);
    expect(initial.glassOnlyIndicators).toBe(true);
    expect(initial.extendedTelemetryEnabled).toBe(false);

    // Turning on Additional indicators unlocks indicators and auto-enables extended telemetry.
    const unlocked = await call("settings.update", {
      patch: { labsAllIndicatorsEnabled: true, dictationIndicatorStyle: "caretDot" },
    });
    expect(unlocked.labsAllIndicatorsEnabled).toBe(true);
    expect(unlocked.glassOnlyIndicators).toBe(false);
    expect(unlocked.dictationIndicatorStyle).toBe("caretDot");
    expect(unlocked.extendedTelemetryEnabled).toBe(true);

    // Extended telemetry can be turned off in Privacy without turning off Labs flags.
    const optOutExt = await call("settings.update", { patch: { extendedTelemetryEnabled: false } });
    expect(optOutExt.extendedTelemetryEnabled).toBe(false);
    expect(optOutExt.labsAllIndicatorsEnabled).toBe(true);

    // Turning Additional indicators off reverts indicators back to Glass Pill / Glass Tab.
    const relocked = await call("settings.update", { patch: { labsAllIndicatorsEnabled: false } });
    expect(relocked.glassOnlyIndicators).toBe(true);
    expect(relocked.dictationIndicatorStyle).toBe("bottomPill");
    expect(relocked.bottomPillLayout).toBe("glass");
    expect(relocked.meetingIndicatorStyle).toBe("screenEdge");

    // Turning analyticsEnabled off blocks extended telemetry even when a Labs flag turns on.
    await call("settings.update", { patch: { analyticsEnabled: false } });
    const withAnalyticsOff = await call("settings.update", { patch: { glassPillClearGlass: true } });
    expect(withAnalyticsOff.glassPillClearGlass).toBe(true);
    expect(withAnalyticsOff.extendedTelemetryEnabled).toBe(false);

    // Re-enabling analytics + HIPAA keeps extended telemetry off.
    await call("settings.update", { patch: { analyticsEnabled: true, hipaaMode: true } });
    const withHipaa = await call("settings.update", { patch: { liveFieldStreamingEnabled: true } });
    expect(withHipaa.liveFieldStreamingEnabled).toBe(true);
    expect(withHipaa.extendedTelemetryEnabled).toBe(false);
  });
});

describe("onPush()", () => {
  it("delivers pushes to subscribers until they unsubscribe", async () => {
    const { onPush } = await loadBridge();
    const seen: string[] = [];
    const off = onPush((e) => {
      seen.push(e.name);
    });

    window.__resonantPush?.("feed.changed", undefined);
    window.__resonantPush?.("meeting.level", { me: 0.5, them: 0.25 });
    off();
    window.__resonantPush?.("meeting.changed", undefined);

    expect(seen).toEqual(["feed.changed", "meeting.level"]);
  });

  it("types Swift's wire payloads as Swift sends them", async () => {
    const { onPush } = await loadBridge();
    const events: PushEvent[] = [];
    onPush((e) => {
      events.push(e);
    });

    // What WebUIBridge sends: a nil payload is JSON null, and RecordingState
    // always carries startedAt (null when idle).
    window.__resonantPush?.("feed.changed", null);
    window.__resonantPush?.("meeting.changed", null);
    window.__resonantPush?.("recording.changed", { isRecording: false, startedAt: null });

    expect(events.map((e) => e.name)).toEqual(["feed.changed", "meeting.changed", "recording.changed"]);
    for (const e of events) {
      if (e.name === "feed.changed" || e.name === "meeting.changed") {
        const payload: null = e.payload;
        expect(payload).toBeNull();
      } else if (e.name === "recording.changed") {
        const startedAt: string | null = e.payload.startedAt;
        expect(startedAt).toBeNull();
        expect(e.payload.isRecording).toBe(false);
        expect(e.payload).not.toHaveProperty("source");
      }
    }
  });

  it("passes the payload through and keeps other subscribers", async () => {
    const { onPush } = await loadBridge();
    const first = vi.fn();
    const second = vi.fn();
    const offFirst = onPush(first);
    onPush(second);

    offFirst();
    window.__resonantPush?.("companion.mode", { mode: "panel" });

    expect(first).not.toHaveBeenCalled();
    expect(second).toHaveBeenCalledWith({ name: "companion.mode", payload: { mode: "panel" } });
  });
});
