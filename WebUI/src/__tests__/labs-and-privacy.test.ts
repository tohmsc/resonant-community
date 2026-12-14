import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { FullSettings } from "../bridge";

vi.mock("../bridge", async () => {
  const actual = await vi.importActual<typeof import("../bridge")>("../bridge");
  return {
    ...actual,
    call: vi.fn().mockImplementation(async (method: string) => {
      if (method === "privacy.excludedApps") return { excluded: [], runningApps: [] };
      if (method === "personalization.status") {
        return {
          hipaaMode: false,
          cloudExamplesEnabled: false,
          learnedWordCount: 0,
          exampleCount: 0,
        };
      }
      return {};
    }),
    onPush: vi.fn().mockReturnValue(() => {}),
  };
});

import { LabsSection } from "../screens/Labs";
import { PrivacyScreen } from "../screens/Privacy";

function baseSettings(over: Partial<FullSettings> = {}): FullSettings {
  return {
    showInDock: true,
    launchAtLogin: false,
    betaUpdates: false,
    dictationAtBottom: true,
    hasHardwareNotch: true,
    hotkeyTrigger: "fn",
    hotkeyTriggerLabel: "fn",
    hotkeyMode: "hold",
    hotkeyHoldLockEnabled: true,
    hotkeyDoubleTapLockEnabled: false,
    commandShortcutEnabled: true,
    liveTranscriptPreviewEnabled: true,
    liveFieldStreamingEnabled: false,
    transcriptionLanguage: "auto",
    inputDeviceUID: null,
    availableMics: [],
    memoLiveTranscriptPreviewEnabled: true,
    saveAudioEnabled: true,
    meetingJoinPromptEnabled: true,
    meetingAutoStartEnabled: true,
    meetingAutoStopEnabled: true,
    meetingUseCalendarHints: false,
    meetingUseSelectedMicrophone: false,
    meetingSaveAudio: true,
    meetingDefaultTemplateID: "default",
    templates: [],
    calendarAuthorized: false,
    isLoggedIn: true,
    userEmail: "user@example.com",
    userDisplayName: "User",
    labsAllIndicatorsEnabled: false,
    glassPillClearGlass: false,
    glassCircleEnabled: false,
    glassCircleHideWhenIdle: false,
    isGlassCircleAtHome: true,
    labsMeetingTagsEnabled: false,
    labsSmartAutoStopEnabled: false,
    glassOnlyIndicators: true,
    hipaaMode: false,
    crashDiagnosticsEnabled: true,
    analyticsEnabled: true,
    extendedTelemetryEnabled: false,
    ...over,
  };
}

describe("Labs section and Privacy telemetry controls", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  let host: HTMLDivElement;
  let root: Root;

  const settle = async () => {
    for (let i = 0; i < 3; i++) await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
  };

  beforeEach(() => {
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(() => {
    act(() => root.unmount());
    host.remove();
  });

  it("renders the beta flags on macOS and Windows Smart meeting auto-stop with telemetry link", async () => {
    const onUpdate = vi.fn().mockResolvedValue(undefined);
    const onNavigate = vi.fn();

    act(() => {
      root.render(
        createElement(LabsSection, {
          s: baseSettings({ labsAllIndicatorsEnabled: true, extendedTelemetryEnabled: true }),
          onUpdate,
          onNavigate,
        }),
      );
    });
    await settle();

    expect(host.querySelector("#sec-labs")).not.toBeNull();
    for (const label of [
      "Additional indicators",
      "Clear glass pill",
      "Glass Circle",
      "Type live into the text field",
      "Meeting tags",
      "Smart meeting auto-stop",
    ]) {
      expect(host.querySelector(`[aria-label="${label}"]`)).not.toBeNull();
    }
    expect(host.textContent).toContain("Labs telemetry is on");

    const flag = host.querySelector<HTMLElement>('[aria-label="Clear glass pill"]')!;
    act(() => flag.click());
    expect(onUpdate).toHaveBeenCalledWith({ glassPillClearGlass: true });

    const circleFlag = host.querySelector<HTMLElement>('[aria-label="Glass Circle"]')!;
    act(() => circleFlag.click());
    expect(onUpdate).toHaveBeenCalledWith({ glassCircleEnabled: true });

    const tagsFlag = host.querySelector<HTMLElement>('[aria-label="Meeting tags"]')!;
    act(() => tagsFlag.click());
    expect(onUpdate).toHaveBeenCalledWith({ labsMeetingTagsEnabled: true });

    const smartAutoStopFlag = host.querySelector<HTMLElement>('[aria-label="Smart meeting auto-stop"]')!;
    act(() => smartAutoStopFlag.click());
    expect(onUpdate).toHaveBeenCalledWith({ labsSmartAutoStopEnabled: true });

    const privacyBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Privacy"));
    expect(privacyBtn).toBeDefined();
    act(() => privacyBtn!.click());
    expect(onNavigate).toHaveBeenCalledWith("privacy", "sec-telemetry");

    document.documentElement.classList.add("platform-win");
    try {
      act(() => {
        root.render(createElement(LabsSection, { s: baseSettings(), onUpdate, onNavigate }));
      });
      await settle();
      expect(host.querySelector('[aria-label="Smart meeting auto-stop"]')).not.toBeNull();
      expect(host.querySelector('[aria-label="Glass Circle"]')).not.toBeNull();
      expect(host.querySelector('[aria-label="Meeting tags"]')).not.toBeNull();
      expect(host.querySelector('[aria-label="Additional indicators"]')).not.toBeNull();
      expect(host.querySelector('[aria-label="Clear glass pill"]')).toBeNull();
      expect(host.textContent).toContain("tray icon’s Dictation indicator menu");
      expect(host.textContent).not.toContain("menu bar");
    } finally {
      document.documentElement.classList.remove("platform-win");
    }
  });

  it("reflects HIPAA mode and analytics-off states in the Labs telemetry line", async () => {
    const onUpdate = vi.fn().mockResolvedValue(undefined);

    act(() => {
      root.render(createElement(LabsSection, { s: baseSettings({ hipaaMode: true, extendedTelemetryEnabled: true }), onUpdate }));
    });
    await settle();
    expect(host.textContent).toContain("Blocked by HIPAA");
    expect(host.textContent).toContain("HIPAA Mode keeps all telemetry off");

    act(() => {
      root.render(createElement(LabsSection, { s: baseSettings({ analyticsEnabled: false, extendedTelemetryEnabled: true }), onUpdate }));
    });
    await settle();
    expect(host.textContent).toContain("Paused");
    expect(host.textContent).toContain("Help improve Resonant is off");
  });

  it("merges usage analytics and crash reports into Help improve Resonant, forced off by HIPAA", async () => {
    const onUpdate = vi.fn().mockResolvedValue(undefined);
    const group = () => host.querySelector<HTMLElement>('[aria-label="Help improve Resonant"]')!;
    const btn = (label: string) => [...group().querySelectorAll<HTMLElement>(".set-seg-btn")].find((b) => b.textContent === label)!;

    act(() => {
      root.render(createElement(PrivacyScreen, { s: baseSettings(), onUpdate, onClearedWorkspace: () => {} }));
    });
    await settle();
    expect(btn("On").getAttribute("aria-pressed")).toBe("true");
    act(() => btn("Off").click());
    expect(onUpdate).toHaveBeenCalledWith({ analyticsEnabled: false, crashDiagnosticsEnabled: false });

    act(() => {
      root.render(createElement(PrivacyScreen, { s: baseSettings({ crashDiagnosticsEnabled: false }), onUpdate, onClearedWorkspace: () => {} }));
    });
    await settle();
    expect(btn("Custom")).toBeDefined();

    act(() => {
      root.render(createElement(PrivacyScreen, { s: baseSettings({ hipaaMode: true }), onUpdate, onClearedWorkspace: () => {} }));
    });
    await settle();
    expect(btn("Off").getAttribute("aria-pressed")).toBe("true");
    expect(btn("On").hasAttribute("disabled")).toBe(true);
  });

  it("writes both audio settings from Keep audio recordings", async () => {
    const onUpdate = vi.fn().mockResolvedValue(undefined);
    act(() => {
      root.render(createElement(PrivacyScreen, { s: baseSettings({ saveAudioEnabled: true, meetingSaveAudio: false }), onUpdate, onClearedWorkspace: () => {} }));
    });
    await settle();
    const group = host.querySelector<HTMLElement>('[aria-label="Keep audio recordings"]')!;
    expect(group.textContent).toContain("Custom");
    const on = [...group.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "On")!;
    act(() => on.click());
    expect(onUpdate).toHaveBeenCalledWith({ saveAudioEnabled: true, meetingSaveAudio: true });
  });

  it("renders Extended usage & Labs telemetry in Privacy and disables it when analytics is off or HIPAA is active", async () => {
    const onUpdate = vi.fn().mockResolvedValue(undefined);

    act(() => {
      root.render(
        createElement(PrivacyScreen, {
          s: baseSettings({ extendedTelemetryEnabled: false }),
          onUpdate,
          onClearedWorkspace: () => {},
        }),
      );
    });
    await settle();

    const extSwitch = host.querySelector<HTMLElement>('[aria-label="Extended usage & Labs telemetry"]');
    expect(extSwitch).not.toBeNull();
    expect(extSwitch?.getAttribute("aria-checked")).toBe("false");
    expect(extSwitch?.getAttribute("aria-disabled")).not.toBe("true");
    act(() => extSwitch!.click());
    expect(onUpdate).toHaveBeenCalledWith({ extendedTelemetryEnabled: true });

    act(() => {
      root.render(
        createElement(PrivacyScreen, {
          s: baseSettings({ analyticsEnabled: false, extendedTelemetryEnabled: true }),
          onUpdate,
          onClearedWorkspace: () => {},
        }),
      );
    });
    await settle();
    const disabledByAnalytics = host.querySelector<HTMLElement>('[aria-label="Extended usage & Labs telemetry"]');
    expect(disabledByAnalytics?.getAttribute("aria-checked")).toBe("false");
    expect(disabledByAnalytics?.hasAttribute("disabled") || disabledByAnalytics?.getAttribute("aria-disabled") === "true").toBe(true);

    act(() => {
      root.render(
        createElement(PrivacyScreen, {
          s: baseSettings({ hipaaMode: true, extendedTelemetryEnabled: true }),
          onUpdate,
          onClearedWorkspace: () => {},
        }),
      );
    });
    await settle();
    const disabledByHipaa = host.querySelector<HTMLElement>('[aria-label="Extended usage & Labs telemetry"]');
    expect(disabledByHipaa?.getAttribute("aria-checked")).toBe("false");
    expect(disabledByHipaa?.hasAttribute("disabled") || disabledByHipaa?.getAttribute("aria-disabled") === "true").toBe(true);
  });
});
