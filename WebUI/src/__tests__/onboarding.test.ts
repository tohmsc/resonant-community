import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { OnboardingSnapshot } from "../bridge";

// The first-run flow, rendered against the mock bridge's onboarding scenarios
// (?onbStep, ?onbPerms, ?onbModel, ?onbPractice, ?platform=win).

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

type Mounted = {
  host: HTMLDivElement;
  flush: () => Promise<void>;
  click: (el: Element | null | undefined) => Promise<void>;
  push: (name: string, payload: unknown) => Promise<void>;
  text: () => string;
  button: (label: string | RegExp) => HTMLButtonElement | undefined;
  unmount: () => void;
};

let mounted: Mounted | null = null;
let lastCalls: { method: string; params: unknown }[] = [];

afterEach(() => {
  mounted?.unmount();
  mounted = null;
  document.documentElement.classList.remove("platform-win");
  history.replaceState(null, "", "/");
  vi.doUnmock("../bridge");
  vi.resetModules();
});

type Stub = (params: unknown, real: (m: string, p?: unknown) => Promise<unknown>) => unknown;

async function mount(query: string, opts: { failMethods?: string[]; stubs?: Record<string, Stub> } = {}): Promise<Mounted> {
  history.replaceState(null, "", `/?view=onboarding&${query}`);
  if (query.includes("platform=win")) document.documentElement.classList.add("platform-win");
  vi.resetModules();
  const calls: { method: string; params: unknown }[] = [];
  const fail = new Set(opts.failMethods ?? []);
  const stubs = opts.stubs ?? {};
  vi.doMock("../bridge", async (orig) => {
    const real = await orig<typeof import("../bridge")>();
    const realCall = real.call as (m: string, p?: unknown) => Promise<unknown>;
    return {
      ...real,
      call: (async (method: string, params?: unknown) => {
        calls.push({ method, params });
        if (fail.has(method)) throw new Error(`${method} failed: bridge down`);
        if (stubs[method]) return stubs[method](params, realCall);
        return realCall(method, params);
      }) as typeof real.call,
    };
  });
  lastCalls = calls;
  const { act, createElement } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { Onboarding } = await import("../screens/Onboarding");
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  act(() => root.render(createElement(Onboarding)));
  const flush = async () => {
    for (let i = 0; i < 6; i++) await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
  };
  // The mock bridge loads lazily; wait for the first snapshot before acting.
  for (let i = 0; i < 200 && !host.querySelector(".onb-shell[data-ready]"); i++) await flush();
  expect(host.querySelector(".onb-shell[data-ready]"), "onboarding snapshot loaded").not.toBeNull();
  const m: Mounted = {
    host,
    flush,
    click: async (el) => {
      expect(el, "element to click").toBeTruthy();
      await act(async () => { (el as HTMLElement).click(); });
      await flush();
    },
    push: async (name, payload) => {
      await act(async () => { window.__resonantPush?.(name, payload); });
      await flush();
    },
    text: () => host.textContent ?? "",
    button: (label) => [...host.querySelectorAll("button")].find((b) =>
      typeof label === "string" ? b.textContent?.trim() === label : label.test(b.textContent ?? "")),
    unmount: () => { act(() => root.unmount()); host.remove(); },
  };
  mounted = m;
  return m;
}

const stepLabels = (m: Mounted) => [...m.host.querySelectorAll(".onb-step .onb-step-label")].map((e) => e.textContent);
const currentStep = (m: Mounted) => m.host.querySelector(".onb-shell")?.getAttribute("data-step");

async function snapshot(): Promise<OnboardingSnapshot> {
  const { mock } = await import("../mockBridge");
  return (await mock("onboarding.state", undefined)) as OnboardingSnapshot;
}

describe("onboarding helpers", () => {
  it("splits trigger labels into keycaps", async () => {
    const { triggerKeys } = await import("../screens/Onboarding");
    expect(triggerKeys("FN / Globe")).toEqual(["FN / Globe"]);
    expect(triggerKeys("fn (Globe)")).toEqual(["fn"]);
    expect(triggerKeys("Right Alt")).toEqual(["Right Alt"]);
    expect(triggerKeys("Ctrl + Shift + Space")).toEqual(["Ctrl", "Shift", "Space"]);
    expect(triggerKeys(undefined)).toEqual(["fn"]);
  });

  it("only lists the Access step when it is needed or was visited", async () => {
    const { visibleSteps, previousStep } = await import("../screens/Onboarding");
    expect(visibleSteps(true, false, "welcome")).toEqual(["welcome", "practice", "done"]);
    expect(visibleSteps(false, false, "welcome")).toEqual(["welcome", "permissions", "practice", "done"]);
    expect(visibleSteps(true, true, "practice")).toContain("permissions");
    expect(previousStep("practice", false)).toBe("welcome");
    expect(previousStep("practice", true)).toBe("permissions");
    expect(previousStep("done", false)).toBe("practice");
    expect(previousStep("welcome", true)).toBeNull();
  });
});

describe("fresh macOS flow", () => {
  it("walks welcome → access → practice → done and finishes with agent access", async () => {
    const m = await mount("onbPerms=missing");
    expect(currentStep(m)).toBe("welcome");
    expect(m.host.querySelector(".onb-mark svg")).not.toBeNull();
    expect(m.text()).toMatch(/Speak anywhere, stay private/);
    expect(stepLabels(m)).toEqual(["Welcome", "Access", "Try it", "Done"]);

    await m.click(m.button("Get started"));
    expect(currentStep(m)).toBe("permissions");
    const cont = () => m.button("Continue")!;
    expect(cont().disabled).toBe(true);
    expect(m.text()).toMatch(/Input Monitoring/);
    expect(m.text()).toMatch(/Optional/);

    // Microphone first: still blocked on Accessibility.
    const micRow = m.host.querySelectorAll(".onb-perm")[0]!;
    await m.click(micRow.querySelector("button"));
    expect(cont().disabled).toBe(true);
    const axRow = m.host.querySelectorAll(".onb-perm")[1]!;
    await m.click(axRow.querySelector("button"));
    // Input Monitoring is optional: required access alone unlocks Continue.
    expect((await snapshot()).permissions.inputMonitoring).toBe(false);
    expect(cont().disabled).toBe(false);
    expect(m.text()).toMatch(/Everything Resonant needs is on/);

    await m.click(cont());
    expect(currentStep(m)).toBe("practice");
    expect(m.text()).toContain("Testing Resonant — this is much faster than typing.");
    expect(m.host.querySelector(".onb-caps-hero .key")).not.toBeNull();
    expect(m.button("Continue")!.disabled).toBe(true);
    expect(m.button("Skip for now")).toBeUndefined();

    // Recording: pressed keycap, red dot and a live meter driven by mic.level.
    const snap = await snapshot();
    await m.push("onboarding.changed", { ...snap, isRecording: true });
    expect(m.text()).toMatch(/Listening/);
    expect(m.host.querySelector(".onb-caps-hero .key[data-on]")).not.toBeNull();
    expect(m.host.querySelector(".onb-live-dot")).not.toBeNull();
    await m.push("mic.level", { level: 0.8, active: true });
    const bars = [...m.host.querySelectorAll<HTMLElement>(".onb-meter-bar")];
    expect(bars.length).toBeGreaterThan(10);
    expect(bars[bars.length - 1]!.style.height).not.toBe("12%");

    await m.push("onboarding.changed", { ...snap, isRecording: false, isFinishingCapture: true });
    expect(m.text()).toMatch(/Transcribing/);

    // Captured in this window.
    await m.push("onboarding.changed", { ...snap, practiceOutcome: "transcribed", practicePreview: "Hello from the practice pad", canContinuePractice: true, showsMicrophonePicker: false });
    expect(m.text()).toMatch(/It works/);
    expect(m.text()).toContain("Hello from the practice pad");
    expect(m.text()).toMatch(/Captured right here/);
    expect(m.button("Continue")!.disabled).toBe(false);

    // Delivered to another app.
    await m.push("onboarding.changed", { ...snap, practiceOutcome: "transcribed", practicePreview: "Hello Notes", deliveredAppName: "Notes", canContinuePractice: true, showsMicrophonePicker: false });
    expect(m.text()).toMatch(/Delivered to Notes/);

    await m.push("onboarding.changed", { ...snap, practiceOutcome: "transcribed", practicePreview: "Hello Notes", canContinuePractice: true });
    await m.click(m.button("Continue"));
    expect(currentStep(m)).toBe("done");
    expect(m.text()).toMatch(/You’re ready/);
    expect(m.text()).toMatch(/Dictate anywhere/);
    expect(m.text()).toMatch(/Voice memo/);
    expect(m.text()).toMatch(/Meetings/);
    expect(m.host.querySelectorAll(".onb-shortcuts .key").length).toBeGreaterThanOrEqual(3);
    // A real Base UI switch, not a raw checkbox.
    const sw = m.host.querySelector('.onb-agent [role="switch"]');
    expect(sw).not.toBeNull();
    expect(sw!.getAttribute("aria-checked")).toBe("true");
    expect(m.host.querySelector('input[type="checkbox"]:not([aria-hidden="true"])')).toBeNull();

    await m.click(m.button("Start using Resonant"));
    expect(lastCalls).toContainEqual({ method: "onboarding.finish", params: { enableAgentAccess: true } });
  });

  it("finishes with agent access off when the switch is turned off", async () => {
    const m = await mount("onbStep=done");
    const sw = m.host.querySelector('.onb-agent [role="switch"]')!;
    await m.click(sw);
    expect(sw.getAttribute("aria-checked")).toBe("false");
    await m.click(m.button("Start using Resonant"));
    expect(lastCalls).toContainEqual({ method: "onboarding.finish", params: { enableAgentAccess: false } });
  });

  it("skips the Access step when everything is already allowed", async () => {
    const m = await mount("onbPerms=granted");
    expect(stepLabels(m)).toEqual(["Welcome", "Try it", "Done"]);
    await m.click(m.button("Get started"));
    expect(currentStep(m)).toBe("practice");
    await m.click(m.button("Back"));
    expect(currentStep(m)).toBe("welcome");
  });
});

describe("fresh Windows flow", () => {
  it("goes straight to practice with a mic, with PC keycaps, and Back returns to welcome", async () => {
    const m = await mount("platform=win&onbPerms=granted");
    expect(stepLabels(m)).toEqual(["Welcome", "Try it", "Done"]);
    expect(m.text()).toMatch(/on this PC/);
    await m.click(m.button("Get started"));
    expect(currentStep(m)).toBe("practice");
    const cap = m.host.querySelector(".onb-caps-hero .key")!;
    expect(cap.getAttribute("data-platform")).toBe("pc");
    expect(cap.textContent).toMatch(/Alt/);
    expect(m.text()).toMatch(/Hold Right Alt and read this/);
    await m.click(m.button("Back"));
    expect(currentStep(m)).toBe("welcome");
  });

  it("shows microphone recovery without a mic and unlocks once one appears", async () => {
    const m = await mount("platform=win&onbPerms=missing");
    await m.click(m.button("Get started"));
    expect(currentStep(m)).toBe("permissions");
    expect(m.text()).toMatch(/Connect a microphone/);
    expect(m.text()).not.toMatch(/Accessibility/);
    expect(m.button("Check again")).toBeDefined();
    expect(m.button("Open Settings")).toBeDefined();
    expect(m.button("Continue")!.disabled).toBe(true);

    // A mic is plugged in: the next snapshot unlocks the step.
    const snap = await snapshot();
    await m.push("onboarding.changed", { ...snap, permissions: { ...snap.permissions, microphone: true } });
    expect(m.text()).toMatch(/Microphone connected/);
    expect(m.button("Continue")!.disabled).toBe(false);
  });
});

describe("speech model states", () => {
  it("shows download progress and status", async () => {
    const m = await mount("onbStep=practice&onbModel=downloading");
    expect(m.text()).toMatch(/Getting your speech model ready/);
    expect(m.text()).toContain("42%");
    expect(m.text()).toContain("Downloading Parakeet v3…");
    expect(m.host.querySelector('.onb-bar[role="progressbar"]')?.getAttribute("aria-valuenow")).toBe("42");
  });

  it("shows the loading phase as indeterminate", async () => {
    const m = await mount("onbStep=practice&onbModel=loading");
    expect(m.text()).toMatch(/Almost ready/);
    expect(m.text()).toContain("Loading model…");
    expect(m.host.querySelector(".onb-bar[data-indeterminate]")).not.toBeNull();
  });

  it("offers Retry and the skip escape hatch after a download error", async () => {
    const m = await mount("onbStep=practice&onbModel=error");
    expect(m.text()).toMatch(/didn’t download/);
    expect(m.button("Retry download")).toBeDefined();
    expect(m.button("Skip for now")).toBeDefined();
  });

  it("offers a download when the model never started", async () => {
    // Stubbed so the mock's timed download can't leak into later tests.
    const m = await mount("onbStep=practice&onbModel=missing", {
      stubs: {
        "onboarding.downloadModel": async (_p, real) => {
          const snap = (await real("onboarding.state")) as OnboardingSnapshot;
          return { ...snap, model: { ...snap.model, isDownloading: true, progress: 0.05, statusText: "Downloading Parakeet v3…" } };
        },
      },
    });
    const dl = m.button("Download Parakeet v3");
    expect(dl).toBeDefined();
    await m.click(dl);
    expect(lastCalls.some((c) => c.method === "onboarding.downloadModel")).toBe(true);
    expect(m.text()).toMatch(/Getting your speech model ready/);
  });

  it("mentions the background download on the welcome step", async () => {
    const m = await mount("onbModel=downloading");
    expect(m.text()).toMatch(/Getting Parakeet v3 ready in the background · 42%/);
  });
});

describe("practice failures and recovery", () => {
  it("highlights the mic picker after a mic start failure", async () => {
    const m = await mount("onbStep=practice&onbPractice=micfail");
    expect(m.text()).toMatch(/microphone didn’t start/i);
    expect(m.host.querySelector('.onb-ctl[data-attention] select[aria-label="Microphone"]')).not.toBeNull();
    expect(m.button("Check again")).toBeDefined();
    expect(m.button("Skip for now")).toBeDefined();
  });

  it("coaches after an empty attempt and keeps skip hidden until the second", async () => {
    const m = await mount("onbStep=practice");
    const snap = await snapshot();
    await m.push("onboarding.changed", { ...snap, failedAttempts: 1, lastFailureWasMicrophoneStart: false });
    expect(m.text()).toMatch(/Didn’t catch any speech/);
    expect(m.button("Skip for now")).toBeUndefined();
    await m.push("onboarding.changed", { ...snap, failedAttempts: 2, skipReason: "attempt_failed" });
    expect(m.button("Skip for now")).toBeDefined();
  });

  it("unlocks skip on timeout and skipping lands on Done", async () => {
    const m = await mount("onbStep=practice&onbPractice=timeout");
    await m.click(m.button("Skip for now"));
    expect(currentStep(m)).toBe("done");
  });

  it("switches to Right Option in one click when fn is unreliable", async () => {
    const m = await mount("onbStep=practice&onbPractice=fn");
    expect(m.text()).toMatch(/emoji picker/);
    await m.click(m.button("Use Right Option"));
    const snap = await snapshot();
    expect(snap.triggerKey).toBe("rightOption");
    expect(m.host.querySelector(".onb-note")).toBeNull();
    expect(m.text()).toMatch(/Hold Right Option and read this/);
  });
});

describe("already activated / reopened", () => {
  it("can continue at once or show a fresh test", async () => {
    const m = await mount("onbStep=practice&onbPractice=already");
    expect(m.text()).toMatch(/You’ve dictated here before/);
    expect(m.button("Continue")!.disabled).toBe(false);
    const snap = await snapshot();
    await m.push("onboarding.changed", { ...snap, practicePreview: "A brand new test" });
    expect(m.text()).toMatch(/It works/);
    expect(m.text()).toContain("A brand new test");
  });

  it("shows live listening and transcribing states when trying again after a preview", async () => {
    const m = await mount("onbStep=practice&onbPractice=transcribed");
    expect(m.text()).toMatch(/It works/);
    const snap = await snapshot();

    await m.push("onboarding.changed", { ...snap, isRecording: true });
    expect(m.text()).toMatch(/Listening/);
    expect(m.host.querySelector('[role="meter"]')).not.toBeNull();
    expect(m.host.querySelector(".onb-live-dot")).not.toBeNull();

    await m.push("onboarding.changed", { ...snap, isRecording: false, isFinishingCapture: true });
    expect(m.text()).toMatch(/Transcribing/);

    await m.push("onboarding.changed", { ...snap, isRecording: false, isFinishingCapture: false, practicePreview: "Second try worked" });
    expect(m.text()).toMatch(/It works/);
    expect(m.text()).toContain("Second try worked");
  });
});

describe("done shortcuts", () => {
  it("shows Voice memo for non-Control triggers and hides it when Control is part of the trigger", async () => {
    const m = await mount("onbStep=done");
    expect(m.text()).toMatch(/Voice memo/);
    const snap = await snapshot();

    await m.push("onboarding.changed", { ...snap, step: "done", triggerKey: "rightControl", triggerKeyLabel: "Right Ctrl" });
    expect(m.text()).not.toMatch(/Voice memo/);

    await m.push("onboarding.changed", { ...snap, step: "done", triggerKey: "controlOption", triggerKeyLabel: "Ctrl + Alt" });
    expect(m.text()).not.toMatch(/Voice memo/);

    await m.push("onboarding.changed", { ...snap, step: "done", triggerKey: "rightOption", triggerKeyLabel: "Right Option" });
    expect(m.text()).toMatch(/Voice memo/);
  });
});

describe("bridge errors never leave the flow stuck", () => {
  it("shows setStep failures and re-enables the button", async () => {
    const m = await mount("onbPerms=granted", { failMethods: ["onboarding.setStep"] });
    await m.click(m.button("Get started"));
    expect(m.host.querySelector('[role="alert"]')?.textContent).toMatch(/bridge down/);
    expect(currentStep(m)).toBe("welcome");
    expect(m.button("Get started")!.disabled).toBe(false);
  });

  it("shows finish failures and lets the user retry", async () => {
    const m = await mount("onbStep=done", { failMethods: ["onboarding.finish"] });
    await m.click(m.button("Start using Resonant"));
    expect(m.host.querySelector('[role="alert"]')?.textContent).toMatch(/onboarding.finish failed/);
    const btn = m.button("Start using Resonant")!;
    expect(btn.disabled).toBe(false);
  });
});

describe("design rules", () => {
  it("uses no sparkle or star icons anywhere in onboarding", async () => {
    const here = dirname(fileURLToPath(import.meta.url));
    const src = readFileSync(join(here, "../screens/Onboarding.tsx"), "utf8");
    expect(src).not.toMatch(/sparkle|Icons\.star|[✨★✦⭐]/i);
    for (const q of ["onbStep=welcome", "onbStep=practice&onbPractice=transcribed", "onbStep=done"]) {
      const m = await mount(q);
      expect(m.host.innerHTML).not.toMatch(/sparkle|[✨★✦⭐]/i);
      m.unmount();
      mounted = null;
    }
  });

  it("keeps the native snapshot fields the UI relies on", () => {
    const here = dirname(fileURLToPath(import.meta.url));
    const repoRoot = resolve(here, "../../..");
    const swift = readFileSync(join(repoRoot, "Sources/Resonant/UI/WebMain/WebUIBridge+Onboarding.swift"), "utf8");
    const rust = readFileSync(join(repoRoot, "Windows/src/app_state.rs"), "utf8");
    for (const field of ["canContinuePractice", "showsMicrophonePicker", "skipReason", "practicePreview", "deliveredAppName", "isFinishingCapture"]) {
      expect(swift).toContain(`let ${field}`);
    }
    expect(rust).toMatch(/pub fn can_continue_practice/);
    expect(rust).toMatch(/pub fn skip_reason/);
    expect(swift).toMatch(/selectPrimaryHotkeyTrigger\(trigger\)/);
  });
});
