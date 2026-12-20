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
import { SettingsScreen } from "../screens/Settings";
import { invalidateFullSettingsCache } from "../settingsCache";
import { MCPRemoteSection } from "../components/MCPRemoteSection";
import { call, type RemoteMCPStatus } from "../bridge";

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

  it("toggles HIPAA mode on and off and disables ambient local context when HIPAA is active", async () => {
    const onUpdate = vi.fn().mockResolvedValue(undefined);

    act(() => {
      root.render(
        createElement(PrivacyScreen, {
          s: baseSettings({ hipaaMode: false, contextMetadataEnabled: true, ambientContextEnabled: true }),
          onUpdate,
          onClearedWorkspace: () => {},
        }),
      );
    });
    await settle();

    const hipaaOff = host.querySelector<HTMLElement>('[aria-label="HIPAA mode"]');
    expect(hipaaOff).not.toBeNull();
    expect(hipaaOff?.getAttribute("aria-checked")).toBe("false");
    expect(host.querySelector<HTMLElement>('[aria-label="Ambient local context"]')?.getAttribute("aria-checked")).toBe("true");
    act(() => hipaaOff!.click());
    expect(onUpdate).toHaveBeenCalledWith({ hipaaMode: true });

    act(() => {
      root.render(
        createElement(PrivacyScreen, {
          s: baseSettings({ hipaaMode: true, contextMetadataEnabled: true, ambientContextEnabled: true }),
          onUpdate,
          onClearedWorkspace: () => {},
        }),
      );
    });
    await settle();

    const hipaaOn = host.querySelector<HTMLElement>('[aria-label="HIPAA mode"]');
    expect(hipaaOn?.getAttribute("aria-checked")).toBe("true");
    const ambientDisabled = host.querySelector<HTMLElement>('[aria-label="Ambient local context"]');
    expect(ambientDisabled?.getAttribute("aria-checked")).toBe("false");
    expect(ambientDisabled?.hasAttribute("disabled") || ambientDisabled?.getAttribute("aria-disabled") === "true").toBe(true);
    act(() => hipaaOn!.click());
    expect(onUpdate).toHaveBeenCalledWith({ hipaaMode: false });
  });

  it("shows Windows audio suppression under HIPAA mode and surfaces settingsError in Privacy", async () => {
    const onUpdate = vi.fn().mockResolvedValue(undefined);
    const onRetrySettings = vi.fn();

    document.documentElement.classList.add("platform-win");
    try {
      act(() => {
        root.render(
          createElement(PrivacyScreen, {
            s: baseSettings({ hipaaMode: true, saveAudioEnabled: true, meetingSaveAudio: true }),
            settingsError: "Disk full while saving settings.json",
            onRetrySettings,
            onUpdate,
            onClearedWorkspace: () => {},
          }),
        );
      });
      await settle();

      const audioGroup = host.querySelector<HTMLElement>('[aria-label="Keep audio recordings"]')!;
      const btn = (label: string) => [...audioGroup.querySelectorAll<HTMLElement>(".set-seg-btn")].find((b) => b.textContent === label)!;
      expect(btn("Off").getAttribute("aria-pressed")).toBe("true");
      expect(btn("On").hasAttribute("disabled")).toBe(true);
      expect(host.textContent).toContain("Off while HIPAA mode is on.");
      expect(host.textContent).toContain("audio recordings");

      const alert = host.querySelector<HTMLElement>('.scr-err[role="alert"]');
      expect(alert?.textContent).toContain("Disk full while saving settings.json");
      const retry = alert?.querySelector<HTMLButtonElement>("button");
      await act(async () => {
        retry!.click();
      });
      await settle();
      expect(onRetrySettings).toHaveBeenCalledTimes(1);
    } finally {
      document.documentElement.classList.remove("platform-win");
    }
  });

  it("allows disabling an enabled HIPAA-blocked Remote MCP switch while keeping a disabled one locked", async () => {
    const callMock = vi.mocked(call);
    const origImpl = callMock.getMockImplementation();
    const makeRemote = (over: Partial<RemoteMCPStatus> = {}): RemoteMCPStatus => ({
      enabled: false,
      running: false,
      port: null,
      localUrl: "http://127.0.0.1:19223/mcp",
      mode: "tailscale_funnel",
      tunnelState: "blocked_hipaa",
      tunnelDetail: "Remote MCP URLs and tunnels are disabled while HIPAA mode is enabled.",
      publicUrl: null,
      activeUrl: "http://127.0.0.1:19223/mcp",
      secretPathEnabled: false,
      secretPathUrl: null,
      bearerToken: "rmcp_test",
      pairingCode: "4K9P-7Q2M",
      customPublicUrl: "",
      hasCloudflareTunnelToken: false,
      cloudflaredInstalled: true,
      tailscaleInstalled: true,
      tailscaleRunning: true,
      tailscaleDnsName: "mac.tail1234.ts.net",
      hipaaBlocked: true,
      oauthClients: [],
      claudeCliCommand: "",
      codexCliCommand: "",
      httpJsonConfig: "{}",
      ...over,
    });

    try {
      let currentRemote = makeRemote({ enabled: false, hipaaBlocked: true });
      callMock.mockImplementation(async (method: string) => {
        if (method === "mcp.remoteStatus") return currentRemote;
        if (method === "mcp.remoteConfigure") {
          currentRemote = makeRemote({ enabled: false, hipaaBlocked: true, tunnelState: "off" });
          return currentRemote;
        }
        return {};
      });

      act(() => {
        root.render(createElement(MCPRemoteSection, { active: true }));
      });
      await settle();

      const isSwitchDisabled = (el: HTMLElement | null) =>
        Boolean(el && (el.hasAttribute("disabled") || el.getAttribute("aria-disabled") === "true"));

      const disabledSwitch = host.querySelector<HTMLElement>('[aria-label="Enable Remote MCP URL"]');
      expect(isSwitchDisabled(disabledSwitch)).toBe(true);
      expect(host.textContent).toContain("Turn it off in Settings → Privacy");

      currentRemote = makeRemote({ enabled: true, hipaaBlocked: true });
      act(() => root.unmount());
      root = createRoot(host);
      act(() => {
        root.render(createElement(MCPRemoteSection, { active: true }));
      });
      await settle();

      const enabledSwitch = host.querySelector<HTMLElement>('[aria-label="Enable Remote MCP URL"]');
      expect(enabledSwitch).not.toBeNull();
      expect(isSwitchDisabled(enabledSwitch)).toBe(false);
      expect(host.textContent).toContain("Turn this switch off to keep it off");

      await act(async () => {
        enabledSwitch!.click();
      });
      await settle();

      expect(callMock).toHaveBeenCalledWith(
        "mcp.remoteConfigure",
        expect.objectContaining({ enabled: false }),
      );
      expect(isSwitchDisabled(host.querySelector<HTMLElement>('[aria-label="Enable Remote MCP URL"]'))).toBe(true);
    } finally {
      if (origImpl) callMock.mockImplementation(origImpl);
    }
  });

  it("preserves failed HIPAA update error across rollback reload until explicit retry succeeds", async () => {
    const callMock = vi.mocked(call);
    const origImpl = callMock.getMockImplementation();
    const persisted = baseSettings({ hipaaMode: false });

    try {
      invalidateFullSettingsCache();
      callMock.mockImplementation((async (method: string) => {
        if (method === "settings.full") return persisted;
        if (method === "settings.update") throw new Error("Failed to write settings.json");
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
      }) as unknown as typeof call);

      await act(async () => {
        root.render(createElement(SettingsScreen, { page: "privacy", onOpenImport: () => {} }));
      });
      await settle();

      const hipaaSwitch = host.querySelector<HTMLElement>('[aria-label="HIPAA mode"]');
      expect(hipaaSwitch?.getAttribute("aria-checked")).toBe("false");

      await act(async () => {
        hipaaSwitch!.click();
      });
      await settle();

      // Error remains visible even after rollback settings.full reload succeeds, and switch rolls back.
      const alert = host.querySelector<HTMLElement>('.scr-err[role="alert"]');
      expect(alert?.textContent).toContain("Failed to write settings.json");
      expect(host.querySelector<HTMLElement>('[aria-label="HIPAA mode"]')?.getAttribute("aria-checked")).toBe("false");

      const retry = alert?.querySelector<HTMLButtonElement>("button");
      await act(async () => {
        retry!.click();
      });
      await settle();

      expect(host.querySelector<HTMLElement>('.scr-err[role="alert"]')).toBeNull();
    } finally {
      invalidateFullSettingsCache();
      if (origImpl) callMock.mockImplementation(origImpl);
    }
  });

  it("shows legacy Share correction examples opt-out in Privacy only when enabled outside HIPAA mode", async () => {
    const onUpdate = vi.fn().mockResolvedValue(undefined);
    const noop = () => {};

    act(() => {
      root.render(
        createElement(PrivacyScreen, {
          s: baseSettings({ cloudPersonalizationExamplesEnabled: false, hipaaMode: false }),
          onUpdate,
          onClearedWorkspace: noop,
        }),
      );
    });
    await settle();
    expect(host.querySelector("#sec-cloud-examples")).toBeNull();

    act(() => {
      root.render(
        createElement(PrivacyScreen, {
          s: baseSettings({ cloudPersonalizationExamplesEnabled: true, hipaaMode: true }),
          onUpdate,
          onClearedWorkspace: noop,
        }),
      );
    });
    await settle();
    expect(host.querySelector("#sec-cloud-examples")).toBeNull();

    act(() => {
      root.render(
        createElement(PrivacyScreen, {
          s: baseSettings({ cloudPersonalizationExamplesEnabled: true, hipaaMode: false }),
          onUpdate,
          onClearedWorkspace: noop,
        }),
      );
    });
    await settle();

    const row = host.querySelector<HTMLElement>("#sec-cloud-examples");
    expect(row).not.toBeNull();
    expect(row?.textContent).toContain("limited automatic redaction");
    expect(row?.textContent).toContain("stop sending correction snippets");
    expect(row?.textContent).not.toContain("keep all corrections on this device");
    const turnOff = row?.querySelector<HTMLButtonElement>("button");
    expect(turnOff?.textContent?.trim()).toBe("Turn off");

    act(() => {
      turnOff?.click();
    });
    await settle();
    expect(onUpdate).toHaveBeenCalledWith({ cloudPersonalizationExamplesEnabled: false });
  });
});
