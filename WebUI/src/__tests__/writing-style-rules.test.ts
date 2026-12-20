import { act, createElement, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { AIStatus, DictionaryEntry, PersonalizationStatus, WritingStyleRule } from "../bridge";
import { WritingStyleRules } from "../components/WritingStyleRules";
import { announceSettingsChanged } from "../hotkeys";
import { WritingAdvanced, WritingStyleRow } from "../screens/Writing";
import {
  enqueueFullSettingsUpdate,
  fetchFullSettings,
  invalidateFullSettingsCache,
  peekLatestFullSettings,
  primeFullSettingsCache,
} from "../settingsCache";
import { useFullSettings } from "../screens/settings/useFullSettings";
import { VocabularyScreen } from "../screens/Vocabulary";
import {
  CHAT_APPS,
  CHAT_HOSTS,
  EMAIL_HOSTS,
  EXACT_CHAT_APPS,
  SURFACES,
  addAppRule,
  appRule,
  cleanMatch,
  findByMatch,
  isDictationAICleanupAvailable,
  notePaused,
  patchRule,
  removeRule,
  rulePreview,
  ruleSummary,
  rulesContextPausedReason,
  surfaceRule,
} from "../writingStyleRules";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

function setInputValue(input: HTMLInputElement, value: string) {
  const desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value");
  desc?.set?.call(input, value);
  input.dispatchEvent(new Event("input", { bubbles: true }));
}

const flushAsync = async () => {
  for (let i = 0; i < 6; i += 1) {
    await Promise.resolve();
  }
  await new Promise((resolve) => setTimeout(resolve, 0));
};

function makePers(overrides: Partial<PersonalizationStatus> = {}): PersonalizationStatus {
  return {
    disclosureLocalMemory: "Local only",
    disclosureCloudExamples: "Cloud examples",
    disclosureDeviceConsent: "Device consent",
    disclosureHipaaDisabled: "HIPAA disabled",
    debugDiagnosticsAvailable: false,
    hipaaMode: false,
    cloudExamplesEnabled: false,
    effectiveCloudExamplesEnabled: false,
    eligibleTermsCount: 0,
    eligibleHabitsCount: 0,
    eligibleFormattingCount: 0,
    correctionEventsCount: 0,
    outcomeStatusText: "None",
    outcomesCoverageText: "—",
    outcomesNoEditText: "—",
    entities: [],
    formatPreferences: [],
    styles: [],
    ...overrides,
  };
}

let activeRoot: Root | null = null;
let activeContainer: HTMLDivElement | null = null;

afterEach(async () => {
  if (activeRoot) {
    const root = activeRoot;
    activeRoot = null;
    await act(async () => {
      root.unmount();
    });
  }
  if (activeContainer) {
    activeContainer.remove();
    activeContainer = null;
  }
  delete window.webkit;
  invalidateFullSettingsCache();
  document.body.innerHTML = "";
  vi.restoreAllMocks();
});

describe("writingStyleRules pure helpers", () => {
  it("normalizes pasted site URLs and matches case-insensitively", () => {
    expect(cleanMatch("https://www.linear.app/example-workspace/ENG-1?tab=comments")).toBe("linear.app");
    expect(cleanMatch("http://MAIL.GOOGLE.COM/mail/u/0/")).toBe("mail.google.com");
    expect(cleanMatch("https://alice:example@portal.example.com/path")).toBe("portal.example.com");
    expect(cleanMatch("https://opaque-token@portal.example.com/path")).toBe("portal.example.com");
    expect(cleanMatch("www.linear.app/example-workspace")).toBe("linear.app");
    expect(cleanMatch("www.Linear.App")).toBe("linear.app");
    expect(cleanMatch("example.com:8443")).toBe("example.com");
    expect(cleanMatch("example.com:8443/app")).toBe("example.com");
    expect(cleanMatch("localhost:3000/app")).toBe("localhost");
    expect(cleanMatch("//user:pass@example.com/docs")).toBe("example.com");
    expect(cleanMatch("//example.com/docs")).toBe("example.com");
    expect(cleanMatch("https://bad host/path")).toBe("");
    expect(cleanMatch("https://")).toBe("");
    expect(cleanMatch("http://:8080")).toBe("");
    expect(cleanMatch("ftp://example.com")).toBe("");
    expect(cleanMatch("file:///etc/hosts")).toBe("");
    expect(cleanMatch("www.")).toBe("");
    expect(cleanMatch("example.com:99999")).toBe("");
    expect(cleanMatch("example.com:abc")).toBe("");
    expect(cleanMatch("user:pass@example.com/docs")).toBe("");
    expect(cleanMatch("alice@example.com")).toBe("");
    expect(cleanMatch("mailto:alice@example.com")).toBe("");
    expect(cleanMatch("javascript:alert(1)")).toBe("");
    expect(cleanMatch("data:text/html,hi")).toBe("");
    expect(cleanMatch("http:example.com")).toBe("");
    expect(cleanMatch("foo/bar")).toBe("");
    expect(cleanMatch("linear.app/example-workspace path")).toBe("");
    expect(cleanMatch("foo..example.com")).toBe("");
    expect(cleanMatch("-bad.example.com")).toBe("");
    expect(cleanMatch("BÜCHER.de")).toBe("xn--bcher-kva.de");
    expect(cleanMatch("BÜCHER.de")).toBe(cleanMatch("https://BÜCHER.de"));
    expect(cleanMatch("https://example.com./")).toBe("example.com");
    expect(cleanMatch("https://www.example.com./path")).toBe("example.com");
    expect(cleanMatch("example.com.")).toBe("example.com");
    expect(cleanMatch("localhost.")).toBe("localhost");
    expect(cleanMatch("https://bücher.de./shop")).toBe("xn--bcher-kva.de");
    expect(cleanMatch("example.com..")).toBe("");
    expect(cleanMatch("https://example.com../")).toBe("");
    expect(cleanMatch("https://bücher.de../shop")).toBe("");
    expect(cleanMatch(".example.com")).toBe("");
    expect(cleanMatch("www..")).toBe("");
    expect(cleanMatch("MAIL.GOOGLE.COM")).toBe("mail.google.com");
    expect(cleanMatch("   Slack   Desktop  ")).toBe("Slack Desktop");
    expect(cleanMatch("com.tinyspeck.slackmacgap")).toBe("com.tinyspeck.slackmacgap");
    expect(cleanMatch("win.chrome.exe")).toBe("win.chrome.exe");

    const rules: WritingStyleRule[] = [
      { ...appRule("mail.google.com", "Gmail"), id: "r1" },
      { ...appRule("Slack", "Slack"), id: "r2" },
    ];
    expect(findByMatch(rules, "MAIL.GOOGLE.COM")?.id).toBe("r1");
    expect(findByMatch(rules, "MAIL.GOOGLE.COM", "r1")).toBeUndefined();
    expect(findByMatch(rules, "slack")?.id).toBe("r2");
  });

  it("materializes built-in surface rules on edit and ignores removed app rules", () => {
    const chatDef = SURFACES[0];
    const base = surfaceRule([], chatDef);
    expect(base.id).toBe("surface-chat");
    expect(base.scope).toBe("chat");
    expect(base.label).toBe("Messages");

    const next = patchRule([], base, { openingCase: "lowercase", trailingPeriod: "omit" });
    expect(next).toHaveLength(1);
    expect(next[0].openingCase).toBe("lowercase");
    expect(next[0].trailingPeriod).toBe("omit");

    // Materializing an absent built-in surface must start from defaults rather than stale optimistic fields.
    const cleanFromStale = patchRule([], { ...base, instruction: "stale note" }, { openingCase: "lowercase" });
    expect(cleanFromStale[0].openingCase).toBe("lowercase");
    expect(cleanFromStale[0].instruction).toBe("");

    const orphanApp = appRule("Slack", "Slack");
    expect(patchRule(next, orphanApp, { instruction: "Be brief" })).toBe(next);

    // Target-identity & duplicate/limit guards on app rules during queue rebasing.
    const slackApp = { ...appRule("Slack", "Slack"), id: "app-slack-1", polishLevel: "verbatim" as const };
    const discordApp = { ...appRule("Discord", "Discord"), id: "app-discord-1" };
    const baseApps = [slackApp, discordApp];

    // Mismatched appMatch (e.g. after a rejected rename from Slack -> Discord) rejects queued edits & deletes.
    expect(patchRule(baseApps, { ...slackApp, appMatch: "Discord" }, { polishLevel: "polished" })).toBe(baseApps);
    expect(removeRule(baseApps, { ...slackApp, appMatch: "Discord" })).toBe(baseApps);
    // Duplicate rename or add against committed rules is rejected.
    expect(patchRule(baseApps, slackApp, { appMatch: "discord" })).toBe(baseApps);
    expect(addAppRule(baseApps, { ...appRule("Slack", "Slack"), id: "app-slack-dup" })).toBe(baseApps);
  });

  it("summarizes rules, paused AI note reasons, and live previews across options", () => {
    const rule: WritingStyleRule = {
      ...appRule("Slack", "Slack"),
      polishLevel: "polished",
      openingCase: "lowercase",
      trailingPeriod: "omit",
      autoBullets: "off",
      instruction: "Keep punchy",
    };
    expect(ruleSummary(rule)).toBe("Polished · Lowercase · No period · No bullets · AI note");
    expect(ruleSummary({ ...rule, enabled: false })).toBe("Off · Polished · Lowercase · No period · No bullets · AI note");

    expect(notePaused(rule, false, { chat: "clean" })).toBe("Paused while AI cleanup is off.");
    expect(notePaused({ ...rule, polishLevel: "verbatim" }, true, { chat: "clean" })).toBe(
      "Paused while the style is Verbatim.",
    );
    expect(notePaused({ ...rule, polishLevel: null }, true, { chat: "verbatim" })).toBe(
      "Paused while the style is Verbatim.",
    );
    expect(notePaused(rule, true, { chat: "clean" })).toBeNull();

    const previewLowerNoPeriod = rulePreview(
      { ...appRule("Slack", "Slack"), openingCase: "lowercase", trailingPeriod: "omit" },
      { chat: "clean" },
      true,
    );
    expect(previewLowerNoPeriod.before).toMatch(/\.$/);
    expect(previewLowerNoPeriod.after.startsWith("y")).toBe(true);
    expect(previewLowerNoPeriod.after.endsWith(".")).toBe(false);

    const previewSentenceAlways = rulePreview(
      { ...appRule("Cursor", "Cursor"), openingCase: "sentence_case", trailingPeriod: "always" },
      { other: "clean" },
      true,
    );
    expect(previewSentenceAlways.before[0]).toBe(previewSentenceAlways.before[0].toLowerCase());
    expect(previewSentenceAlways.before.endsWith(".")).toBe(false);
    expect(previewSentenceAlways.after[0]).toBe(previewSentenceAlways.after[0].toUpperCase());
    expect(previewSentenceAlways.after.endsWith(".")).toBe(true);

    const previewPunctOff = rulePreview(
      { ...appRule("Cursor", "Cursor"), openingCase: "sentence_case", trailingPeriod: "always" },
      { other: "clean" },
      false,
    );
    expect(previewPunctOff.after.endsWith(".")).toBe(false);

    const previewNoBullets = rulePreview(
      { ...appRule("Slack", "Slack"), autoBullets: "off" },
      { chat: "clean" },
      true,
    );
    expect(previewNoBullets.before).toContain("•");
    expect(previewNoBullets.after).not.toContain("•");
  });
});

describe("WritingStyleRules component", () => {
  function mountRules(initial: WritingStyleRule[] = []) {
    const savedSnapshots: WritingStyleRule[][] = [];

    function Harness() {
      const [rules, setRules] = useState<WritingStyleRule[]>(initial);
      return createElement(WritingStyleRules, {
        rules,
        aiCleanupEnabled: true,
        autoPunctuationEnabled: true,
        defaultPolish: { chat: "clean", email: "polished", other: "clean" },
        onChange: async (next) => {
          savedSnapshots.push(next);
          setRules(next);
        },
      });
    }

    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    const renderNow = async () => {
      await act(async () => {
        root.render(createElement(Harness));
        await flushAsync();
      });
    };

    const clickBtn = async (btn: HTMLButtonElement) => {
      await act(async () => {
        btn.click();
        await flushAsync();
      });
    };

    return { container, savedSnapshots, renderNow, clickBtn };
  }

  it("edits a built-in surface rule, adds presets & custom site rules, checks duplicates, and removes rules", async () => {
    const { container, savedSnapshots, renderNow, clickBtn } = mountRules();
    await renderNow();

    // Expand Messages built-in surface rule and turn on lowercase + omit period + AI note.
    const msgToggle = container.querySelector<HTMLButtonElement>("#wsr-head-surface-chat");
    expect(msgToggle).not.toBeNull();
    await clickBtn(msgToggle!);

    const openCaseGroup = container.querySelector('[role="group"][aria-label="Opening case"]')!;
    const lowerBtn = [...openCaseGroup.querySelectorAll("button")].find((b) => b.textContent?.trim() === "lowercase")!;
    await clickBtn(lowerBtn);

    const periodGroup = container.querySelector('[role="group"][aria-label="Trailing period"]')!;
    const omitBtn = [...periodGroup.querySelectorAll("button")].find((b) => b.textContent?.trim() === "Omit period")!;
    await clickBtn(omitBtn);

    const noteInput = container.querySelector<HTMLInputElement>('input[placeholder*="Keep it punchy"]')!;
    await act(async () => {
      setInputValue(noteInput, "No exclamation marks");
      noteInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });

    const latestSurface = savedSnapshots[savedSnapshots.length - 1].find((r) => r.id === "surface-chat");
    expect(latestSurface).toMatchObject({
      scope: "chat",
      openingCase: "lowercase",
      trailingPeriod: "omit",
      instruction: "No exclamation marks",
    });
    expect(container.querySelector(".wsr-after")?.textContent?.endsWith(".")).toBe(false);
    expect(container.textContent).toContain("AI cleanup also follows “No exclamation marks”");

    // Quick-add Slack preset.
    const addSlack = container.querySelector<HTMLButtonElement>('button[aria-label="Add Slack"]')!;
    await clickBtn(addSlack);
    expect(savedSnapshots[savedSnapshots.length - 1].some((r) => r.appMatch === "Slack")).toBe(true);

    // Custom app/site form strips URL to host ("linear.app").
    const addCustom = container.querySelector<HTMLButtonElement>("#wsr-add")!;
    await clickBtn(addCustom);
    const matchInput = container.querySelector<HTMLInputElement>('input[placeholder*="linear.app"]')!;
    const nameInput = container.querySelector<HTMLInputElement>('input[placeholder="Shown in this list"]')!;
    await act(async () => {
      setInputValue(matchInput, "https://www.linear.app/example-workspace");
      setInputValue(nameInput, "Linear");
      await flushAsync();
    });
    const submitAdd = [...container.querySelectorAll<HTMLButtonElement>("button[type='submit']")].find(
      (b) => b.textContent?.trim() === "Add",
    )!;
    await clickBtn(submitAdd);

    const linearRule = savedSnapshots[savedSnapshots.length - 1].find((r) => r.appMatch === "linear.app");
    expect(linearRule).toBeDefined();
    expect(linearRule?.label).toBe("Linear");

    // Duplicate match shows validation error on blur instead of overwriting.
    const editMatchInput = container.querySelector<HTMLInputElement>('.wsr-body input[value="linear.app"]')!;
    await act(async () => {
      setInputValue(editMatchInput, "Slack");
      await flushAsync();
    });
    expect(container.querySelector('[role="alert"]')?.textContent).toContain("Another rule already covers this app or site.");

    // Remove the Linear app rule.
    const removeBtn = [...container.querySelectorAll<HTMLButtonElement>("button")].find((b) =>
      b.textContent?.includes("Remove rule"),
    )!;
    await clickBtn(removeBtn);
    expect(savedSnapshots[savedSnapshots.length - 1].some((r) => r.appMatch === "linear.app")).toBe(false);
    expect(savedSnapshots[savedSnapshots.length - 1].some((r) => r.appMatch === "Slack")).toBe(true);
  });

  it("shows paused summaries and previews when app context is unavailable", async () => {
    expect(rulesContextPausedReason({ hipaaMode: true, contextMetadataEnabled: true }, false)).toBeNull();
    expect(rulesContextPausedReason({ hipaaMode: false, contextMetadataEnabled: true }, true)).toBeNull();
    expect(rulesContextPausedReason({ hipaaMode: true, contextMetadataEnabled: true }, true)).toContain("HIPAA mode is on");
    expect(rulesContextPausedReason({ hipaaMode: false, contextMetadataEnabled: false }, true)).toContain("App context is off in Privacy");

    const pausedRule: WritingStyleRule = {
      ...appRule("Slack", "Slack"),
      id: "app-slack",
      polishLevel: "verbatim",
      openingCase: "lowercase",
      instruction: "Keep casual",
    };
    expect(ruleSummary(pausedRule, true)).toBe("Paused · Verbatim · Lowercase · AI note");
    expect(ruleSummary({ ...pausedRule, enabled: false }, true)).toBe("Off · Verbatim · Lowercase · AI note");

    const reason = "Writing style rules are paused while App context is off in Privacy, because Resonant can’t detect the active app or site. Dictations use the “Everything else” writing style.";
    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    await act(async () => {
      root.render(
        createElement(WritingStyleRules, {
          rules: [pausedRule],
          onChange: () => {},
          aiCleanupEnabled: true,
          autoPunctuationEnabled: true,
          defaultPolish: { chat: "clean", email: "clean", other: "clean" },
          rulesPausedReason: reason,
        }),
      );
      await flushAsync();
    });

    expect(container.querySelector('[role="status"]')?.textContent).toContain("App context is off in Privacy");
    const slackHeader = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack")!;
    expect(slackHeader.textContent).toContain("Paused · Verbatim · Lowercase · AI note");

    await act(async () => {
      slackHeader.click();
      await flushAsync();
    });

    expect(container.textContent).toContain("Paused while app detection is off.");
    expect(container.textContent).not.toContain("Formatting overrides always run locally");
    expect(container.textContent).toContain("When active");
    expect(container.textContent).not.toContain("AI cleanup also follows");
  });

  it("matches native surface classification for AI note status and serializes global style with rule edits", async () => {
    const xRule: WritingStyleRule = { ...appRule("x.com", "X"), id: "app-x", instruction: "Keep casual" };
    expect(notePaused(xRule, true, { chat: "clean", email: "clean", other: "verbatim" })).toBeNull();

    const linearRenamed: WritingStyleRule = {
      ...appRule("linear.app", "Email workspace"),
      id: "app-linear",
      instruction: "Use crisp bullets",
    };
    expect(notePaused(linearRenamed, true, { chat: "clean", email: "clean", other: "verbatim" })).toBe(
      "Paused while the style is Verbatim.",
    );

    const sparkDocs: WritingStyleRule = {
      ...appRule("spark.apache.org", "Spark Docs"),
      id: "app-spark-docs",
      instruction: "Keep code casing",
    };
    expect(notePaused(sparkDocs, true, { chat: "clean", email: "clean", other: "verbatim" })).toBe(
      "Paused while the style is Verbatim.",
    );

    const chromeRule: WritingStyleRule = {
      ...appRule("Google Chrome", "Browser"),
      id: "app-chrome",
      instruction: "Be brief",
    };
    expect(notePaused(chromeRule, true, { chat: "clean", email: "clean", other: "verbatim" })).toBe(
      "Paused on sites whose surface style is Verbatim.",
    );
    expect(notePaused(chromeRule, true, { chat: "verbatim", email: "verbatim", other: "verbatim" })).toBe(
      "Paused while every surface style is Verbatim.",
    );
    expect(notePaused(chromeRule, true, { chat: "clean", email: "clean", other: "clean" })).toBeNull();

    for (const emailMatch of [
      "Tuta",
      "win.tuta.exe",
      "Fastmail",
      "Gmail",
      "Proton Mail",
      "ProtonMail",
      "Tutanota",
      "Mailbird",
      "win.mailbird.exe",
      "eM Client",
      "win.emclient.exe",
      "Mailspring",
    ]) {
      const emailAppRule: WritingStyleRule = {
        ...appRule(emailMatch, emailMatch),
        id: `app-${emailMatch.toLowerCase().replace(/[^a-z0-9]+/g, "-")}`,
        instruction: "Keep formal tone",
      };
      expect(notePaused(emailAppRule, true, { chat: "clean", email: "verbatim", other: "clean" })).toBe(
        "Paused while the style is Verbatim.",
      );
      expect(notePaused(emailAppRule, true, { chat: "clean", email: "clean", other: "clean" })).toBeNull();
    }

    // Shared queue test: two rapid rule edits + Verbatim preset while first settings.update is deferred.
    invalidateFullSettingsCache();
    const initialRules: WritingStyleRule[] = [
      {
        ...appRule("Slack", "Slack"),
        id: "app-slack",
        polishLevel: "polished",
      },
    ];
    let liveState: {
      polishLevelChat: string;
      polishLevelEmail: string;
      polishLevelOther: string;
      autoPunctuationEnabled: boolean;
      contextMetadataEnabled: boolean;
      hipaaMode: boolean;
      emailSignoffName: string;
      writingStyleRules: WritingStyleRule[];
      [key: string]: unknown;
    } = {
      polishLevelChat: "clean",
      polishLevelEmail: "clean",
      polishLevelOther: "clean",
      autoPunctuationEnabled: true,
      contextMetadataEnabled: true,
      hipaaMode: false,
      emailSignoffName: "",
      writingStyleRules: initialRules,
    };
    const updateCalls: { patch: Record<string, unknown>; resolve: () => void }[] = [];
    const postMessage = vi.fn((body: unknown) => {
      if (typeof body !== "object" || body === null) return Promise.resolve(JSON.stringify({}));
      const rec = Object.fromEntries(Object.entries(body));
      const method = typeof rec.method === "string" ? rec.method : "";
      if (method === "settings.full") return Promise.resolve(JSON.stringify(liveState));
      if (method === "smartLinks.list") return Promise.resolve(JSON.stringify([]));
      if (method === "ai.status") {
        return Promise.resolve(
          JSON.stringify({
            dictationCleanupEnabled: true,
            resolvedDictation: { engineId: "cloud" },
          }),
        );
      }
      if (method === "settings.update") {
        const paramsObj = typeof rec.params === "object" && rec.params !== null ? Object.fromEntries(Object.entries(rec.params)) : {};
        const patch = typeof paramsObj.patch === "object" && paramsObj.patch !== null ? Object.fromEntries(Object.entries(paramsObj.patch)) : {};
        return new Promise<string>((res) => {
          updateCalls.push({
            patch,
            resolve: () => {
              liveState = { ...liveState, ...patch };
              res(JSON.stringify(liveState));
            },
          });
        });
      }
      return Promise.resolve(JSON.stringify({}));
    });
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    function Harness() {
      const { s, update } = useFullSettings();
      return createElement(
        "div",
        null,
        createElement(WritingStyleRow, { s, onUpdate: update }),
        createElement(WritingAdvanced, { s, onUpdate: update }),
      );
    }

    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    const findButton = (selector: string, label?: string): HTMLButtonElement => {
      const match = [...container.querySelectorAll<HTMLButtonElement>(selector)].find((b) =>
        label === undefined ? true : b.textContent?.trim() === label,
      );
      if (!match) throw new Error(`Button "${label ?? selector}" not found`);
      return match;
    };

    await act(async () => {
      root.render(createElement(Harness));
      await flushAsync();
    });

    await act(async () => {
      findButton("#wsr-head-app-slack").click();
      await flushAsync();
    });

    const lowercaseBtn = findButton("button", "lowercase");
    const omitBtn = findButton("button", "Omit period");
    const verbatimPresetBtn = findButton("#sec-writing-style button", "Verbatim");

    // Trigger rule edit 1; keep it deferred while triggering rule edit 2 and Verbatim everywhere.
    await act(async () => {
      lowercaseBtn.click();
      await flushAsync();
    });
    expect(updateCalls.length).toBe(1);

    await act(async () => {
      omitBtn.click();
      verbatimPresetBtn.click();
      await flushAsync();
    });
    // Shared serialization: call #2 does not fire until call #1 resolves.
    expect(updateCalls.length).toBe(1);

    await act(async () => {
      updateCalls[0].resolve();
      await flushAsync();
    });
    expect(updateCalls.length).toBe(2);

    await act(async () => {
      updateCalls[1].resolve();
      await flushAsync();
    });
    expect(updateCalls.length).toBe(3);

    await act(async () => {
      updateCalls[2].resolve();
      await flushAsync();
    });

    const readRules = (val: unknown): WritingStyleRule[] => (Array.isArray(val) ? val : []);
    const thirdRules = readRules(updateCalls[2].patch.writingStyleRules);
    expect(thirdRules[0].polishLevel).toBeNull();
    expect(thirdRules[0].openingCase).toBe("lowercase");
    expect(thirdRules[0].trailingPeriod).toBe("omit");

    const finalRules = liveState.writingStyleRules;
    expect(liveState.polishLevelChat).toBe("verbatim");
    expect(liveState.polishLevelEmail).toBe("verbatim");
    expect(liveState.polishLevelOther).toBe("verbatim");
    expect(finalRules[0].polishLevel).toBeNull();
    expect(finalRules[0].openingCase).toBe("lowercase");
    expect(finalRules[0].trailingPeriod).toBe("omit");
  });

  it("aligns mockBridge writingStyleRules validation with native strictness", async () => {
    vi.resetModules();
    const { mock } = await import("../mockBridge");
    const raw = await mock("settings.update", {
      patch: {
        writingStyleRules: [
          {
            id: "bad-scope",
            scope: "invalid_scope",
            appMatch: "Slack",
            label: "Bad",
            enabled: true,
          },
          {
            id: "bad-enabled",
            scope: "app",
            appMatch: "Linear",
            label: "Linear",
            enabled: "false",
          },
          {
            id: "good-default-enabled",
            scope: "app",
            appMatch: "Notion",
            label: "Notion",
          },
        ],
      },
    });
    const rec = typeof raw === "object" && raw !== null ? Object.fromEntries(Object.entries(raw)) : {};
    const rules = Array.isArray(rec.writingStyleRules) ? rec.writingStyleRules : [];
    const first = rules.length > 0 && typeof rules[0] === "object" && rules[0] !== null
      ? Object.fromEntries(Object.entries(rules[0]))
      : {};

    expect(rules.map((r) => (typeof r === "object" && r !== null && "id" in r ? r.id : null))).toEqual([
      "good-default-enabled",
    ]);
    expect(first.enabled).toBe(true);
  });

  it("preserves deferred rule edits across unmount and immediate remount", async () => {
    invalidateFullSettingsCache();
    let liveState = {
      polishLevelChat: "clean",
      polishLevelEmail: "clean",
      polishLevelOther: "clean",
      autoPunctuationEnabled: true,
      contextMetadataEnabled: true,
      hipaaMode: false,
      emailSignoffName: "",
      writingStyleRules: [{ ...appRule("Slack", "Slack"), id: "app-slack" }],
    };
    const updates: { patch: Record<string, unknown>; resolve: () => void }[] = [];
    const postMessage = vi.fn((body: unknown) => {
      if (typeof body !== "object" || body === null) return Promise.resolve("{}");
      const rec = Object.fromEntries(Object.entries(body));
      const method = typeof rec.method === "string" ? rec.method : "";
      if (method === "settings.full") return Promise.resolve(JSON.stringify(liveState));
      if (method === "smartLinks.list") return Promise.resolve("[]");
      if (method === "ai.status") {
        return Promise.resolve(
          JSON.stringify({
            dictationCleanupEnabled: true,
            resolvedDictation: { engineId: "cloud", label: "Cloud", detail: "" },
          }),
        );
      }
      if (method === "settings.update") {
        const pObj = typeof rec.params === "object" && rec.params !== null ? Object.fromEntries(Object.entries(rec.params)) : {};
        const patch = typeof pObj.patch === "object" && pObj.patch !== null ? Object.fromEntries(Object.entries(pObj.patch)) : {};
        return new Promise<string>((res) => {
          updates.push({
            patch,
            resolve: () => {
              liveState = { ...liveState, ...patch };
              res(JSON.stringify(liveState));
            },
          });
        });
      }
      return Promise.resolve("{}");
    });
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    function Harness() {
      const { s, update } = useFullSettings();
      return createElement(WritingAdvanced, { s, onUpdate: update });
    }

    const container = document.createElement("div");
    document.body.appendChild(container);
    activeContainer = container;

    const btn = (label: string, scopeSelector = ".wsr-body") => {
      const scope = container.querySelector(scopeSelector) ?? container;
      const found = [...scope.querySelectorAll<HTMLButtonElement>("button")].find(
        (b) => b.textContent?.trim() === label,
      );
      if (!found) throw new Error(`Button "${label}" in ${scopeSelector} not found`);
      return found;
    };

    const root1 = createRoot(container);
    activeRoot = root1;
    await act(async () => {
      root1.render(createElement(Harness));
      await flushAsync();
    });
    await act(async () => {
      const head = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack");
      if (!head) throw new Error("Slack rule header missing");
      head.click();
      await flushAsync();
    });
    await act(async () => {
      btn("lowercase").click();
      await flushAsync();
    });
    expect(updates.length).toBe(1);

    // Unmount first screen while update #1 is still in-flight, then remount immediately.
    await act(async () => {
      root1.unmount();
      activeRoot = null;
    });
    const root2 = createRoot(container);
    activeRoot = root2;
    await act(async () => {
      root2.render(createElement(Harness));
      await flushAsync();
    });
    await act(async () => {
      const head = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack");
      if (!head) throw new Error("Slack rule header missing after remount");
      head.click();
      await flushAsync();
    });
    await act(async () => {
      btn("Omit period").click();
      await flushAsync();
    });
    // Still serialized behind update #1; update #2 must compose on top of edit #1.
    expect(updates.length).toBe(1);

    await act(async () => {
      updates[0].resolve();
      await flushAsync();
    });
    expect(updates.length).toBe(2);

    await act(async () => {
      updates[1].resolve();
      await flushAsync();
    });

    expect(liveState.writingStyleRules[0].openingCase).toBe("lowercase");
    expect(liveState.writingStyleRules[0].trailingPeriod).toBe("omit");
  });

  it("preserves queued settings writes across announceSettingsChanged and recovers on remount after rejection", async () => {
    invalidateFullSettingsCache();
    let liveState = {
      polishLevelChat: "clean",
      polishLevelEmail: "clean",
      polishLevelOther: "clean",
      autoPunctuationEnabled: true,
      contextMetadataEnabled: true,
      hipaaMode: false,
      emailSignoffName: "",
      writingStyleRules: [{ ...appRule("Slack", "Slack"), id: "app-slack" }],
    };
    const updates: { patch: Record<string, unknown>; resolve: () => void; reject: (err: Error) => void }[] = [];
    const postMessage = vi.fn((body: unknown) => {
      if (typeof body !== "object" || body === null) return Promise.resolve("{}");
      const rec = Object.fromEntries(Object.entries(body));
      const method = typeof rec.method === "string" ? rec.method : "";
      if (method === "settings.full") return Promise.resolve(JSON.stringify(liveState));
      if (method === "smartLinks.list") return Promise.resolve("[]");
      if (method === "ai.status") {
        return Promise.resolve(
          JSON.stringify({
            dictationCleanupEnabled: true,
            resolvedDictation: { engineId: "cloud", label: "Cloud", detail: "" },
          }),
        );
      }
      if (method === "settings.update") {
        const pObj = typeof rec.params === "object" && rec.params !== null ? Object.fromEntries(Object.entries(rec.params)) : {};
        const patch = typeof pObj.patch === "object" && pObj.patch !== null ? Object.fromEntries(Object.entries(pObj.patch)) : {};
        return new Promise<string>((res, rej) => {
          updates.push({
            patch,
            resolve: () => {
              liveState = { ...liveState, ...patch };
              res(JSON.stringify(liveState));
            },
            reject: rej,
          });
        });
      }
      return Promise.resolve("{}");
    });
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    // 1. announceSettingsChanged must not cancel in-flight writes or subsequent queued writes.
    const rulePatch = [{ ...appRule("Slack", "Slack"), id: "app-slack", openingCase: "lowercase" as const }];
    const p1 = enqueueFullSettingsUpdate({ writingStyleRules: rulePatch });
    announceSettingsChanged();
    const p2 = enqueueFullSettingsUpdate({ hipaaMode: true });
    await flushAsync();
    expect(updates.length).toBe(1);
    updates[0].resolve();
    await flushAsync();
    expect(updates.length).toBe(2);
    updates[1].resolve();
    await Promise.all([p1, p2]);
    expect(liveState.hipaaMode).toBe(true);
    expect(liveState.writingStyleRules[0].openingCase).toBe("lowercase");

    // 2. Write rejection after unmount propagates error, reverts optimistic state, and preserves future edits.
    function Harness() {
      const { s, error, update } = useFullSettings();
      return createElement(
        "div",
        null,
        error ? createElement("div", { role: "alert" }, error) : null,
        createElement(WritingAdvanced, { s, onUpdate: update }),
      );
    }

    const container = document.createElement("div");
    document.body.appendChild(container);
    activeContainer = container;
    const btn = (label: string, scopeSelector = ".wsr-body") => {
      const scope = container.querySelector(scopeSelector) ?? container;
      const found = [...scope.querySelectorAll<HTMLButtonElement>("button")].find(
        (b) => b.textContent?.trim() === label,
      );
      if (!found) throw new Error(`Button "${label}" in ${scopeSelector} not found`);
      return found;
    };

    const root1 = createRoot(container);
    activeRoot = root1;
    await act(async () => {
      root1.render(createElement(Harness));
      await flushAsync();
    });
    await act(async () => {
      const head = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack");
      if (!head) throw new Error("Slack rule header missing");
      head.click();
      await flushAsync();
    });
    await act(async () => {
      btn("Omit period").click();
      await flushAsync();
    });
    expect(updates.length).toBe(3);

    await act(async () => {
      root1.unmount();
      activeRoot = null;
    });
    const root2 = createRoot(container);
    activeRoot = root2;
    await act(async () => {
      root2.render(createElement(Harness));
      await flushAsync();
    });

    await act(async () => {
      updates[2].reject(new Error("Save rejected"));
      await flushAsync();
    });

    expect(container.querySelector('[role="alert"]')?.textContent).toContain("Save rejected");
    await act(async () => {
      const head = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack");
      if (!head) throw new Error("Slack rule header missing on remounted screen");
      head.click();
      await flushAsync();
    });
    // Optimistic "Omit period" reverted to authoritative "Inherit".
    expect(btn("Omit period").getAttribute("aria-checked")).not.toBe("true");
    // Subsequent edit still sends to native bridge instead of returning early on null state.
    await act(async () => {
      btn("Always period").click();
      await flushAsync();
    });
    expect(updates.length).toBe(4);
    await act(async () => {
      updates[3].resolve();
      await flushAsync();
    });
    expect(liveState.writingStyleRules[0].trailingPeriod).toBe("always");
  });

  it("rebases queued functional edits after a failed preset write and blocks stale reads from overwriting newer state", async () => {
    invalidateFullSettingsCache();
    let liveState = {
      polishLevelChat: "polished",
      polishLevelEmail: "polished",
      polishLevelOther: "polished",
      autoPunctuationEnabled: true,
      contextMetadataEnabled: true,
      hipaaMode: false,
      emailSignoffName: "",
      writingStyleRules: [{ ...appRule("Slack", "Slack"), id: "app-slack", polishLevel: "verbatim" as const }],
    };
    const updates: { patch: Record<string, unknown>; resolve: () => void; reject: (err: Error) => void }[] = [];
    const postMessage = vi.fn((body: unknown) => {
      if (typeof body !== "object" || body === null) return Promise.resolve("{}");
      const rec = Object.fromEntries(Object.entries(body));
      const method = typeof rec.method === "string" ? rec.method : "";
      if (method === "settings.full") return Promise.resolve(JSON.stringify(liveState));
      if (method === "smartLinks.list") return Promise.resolve("[]");
      if (method === "ai.status") {
        return Promise.resolve(
          JSON.stringify({
            dictationCleanupEnabled: true,
            resolvedDictation: { engineId: "cloud", label: "Cloud", detail: "" },
          }),
        );
      }
      if (method === "settings.update") {
        const pObj = typeof rec.params === "object" && rec.params !== null ? Object.fromEntries(Object.entries(rec.params)) : {};
        const patch = typeof pObj.patch === "object" && pObj.patch !== null ? Object.fromEntries(Object.entries(pObj.patch)) : {};
        return new Promise<string>((res, rej) => {
          updates.push({
            patch,
            resolve: () => {
              liveState = { ...liveState, ...patch };
              res(JSON.stringify(liveState));
            },
            reject: rej,
          });
        });
      }
      return Promise.resolve("{}");
    });
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    function Harness() {
      const { s, error, update } = useFullSettings();
      return createElement(
        "div",
        null,
        error ? createElement("div", { role: "alert" }, error) : null,
        createElement(WritingStyleRow, { s, onUpdate: update }),
        createElement(WritingAdvanced, { s, onUpdate: update }),
      );
    }

    const container = document.createElement("div");
    document.body.appendChild(container);
    activeContainer = container;
    const btn = (label: string, scopeSelector = ".wsr-body") => {
      const scope = container.querySelector(scopeSelector) ?? container;
      const found = [...scope.querySelectorAll<HTMLButtonElement>("button")].find(
        (b) => b.textContent?.trim() === label,
      );
      if (!found) throw new Error(`Button "${label}" in ${scopeSelector} not found`);
      return found;
    };

    const root = createRoot(container);
    activeRoot = root;
    await act(async () => {
      root.render(createElement(Harness));
      await flushAsync();
    });

    // Global preset -> Clean (queued #1), immediately followed by Slack -> lowercase (queued #2).
    await act(async () => {
      btn("Clean", "#sec-writing-style").click();
      await flushAsync();
    });
    await act(async () => {
      const head = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack");
      if (!head) throw new Error("Slack rule header missing");
      head.click();
      await flushAsync();
    });
    await act(async () => {
      btn("lowercase").click();
      await flushAsync();
    });
    expect(updates.length).toBe(1);

    // Reject global Clean write; write #2 must rebase onto committed Verbatim override instead of clearing it.
    await act(async () => {
      updates[0].reject(new Error("Preset write rejected"));
      await flushAsync();
    });
    expect(updates.length).toBe(2);
    const secondRules = updates[1].patch.writingStyleRules;
    expect(Array.isArray(secondRules)).toBe(true);
    const firstRaw = Array.isArray(secondRules) ? secondRules[0] : null;
    const secondSlack =
      typeof firstRaw === "object" && firstRaw !== null ? Object.fromEntries(Object.entries(firstRaw)) : {};
    expect(secondSlack.polishLevel).toBe("verbatim");
    expect(secondSlack.openingCase).toBe("lowercase");

    await act(async () => {
      updates[1].resolve();
      await flushAsync();
    });
    expect(liveState.polishLevelChat).toBe("polished");
    expect(liveState.polishLevelEmail).toBe("polished");
    expect(liveState.polishLevelOther).toBe("polished");
    expect(liveState.writingStyleRules[0].polishLevel).toBe("verbatim");
    expect(liveState.writingStyleRules[0].openingCase).toBe("lowercase");

    await act(async () => {
      root.unmount();
      activeRoot = null;
    });

    // Stale invalidated / pre-force / pre-prime reads must not overwrite newer snapshots.
    invalidateFullSettingsCache();
    const pendingReads: ((v: string) => void)[] = [];
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn((body: unknown) => {
            if (typeof body !== "object" || body === null) return Promise.resolve("{}");
            const rec = Object.fromEntries(Object.entries(body));
            if (rec.method === "settings.full") {
              return new Promise<string>((res) => {
                pendingReads.push(res);
              });
            }
            return Promise.resolve("{}");
          }),
        },
      },
    };

    const readA = fetchFullSettings();
    invalidateFullSettingsCache();
    const readB = fetchFullSettings();
    expect(pendingReads.length).toBe(2);
    pendingReads[1](JSON.stringify({ ...liveState, hipaaMode: true }));
    await readB;
    expect(peekLatestFullSettings()?.hipaaMode).toBe(true);
    pendingReads[0](JSON.stringify({ ...liveState, hipaaMode: false }));
    await readA;
    expect(peekLatestFullSettings()?.hipaaMode).toBe(true);

    // Force refresh and prime also reject delayed earlier responses.
    const readC = fetchFullSettings({ force: true });
    const readD = fetchFullSettings({ force: true });
    expect(pendingReads.length).toBe(4);
    pendingReads[3](JSON.stringify({ ...liveState, hipaaMode: true }));
    const resolvedD = await readD;
    pendingReads[2](JSON.stringify({ ...liveState, hipaaMode: false }));
    await readC;
    expect(peekLatestFullSettings()?.hipaaMode).toBe(true);

    const readE = fetchFullSettings({ force: true });
    expect(pendingReads.length).toBe(5);
    primeFullSettingsCache({ ...resolvedD, hipaaMode: true });
    pendingReads[4](JSON.stringify({ ...liveState, hipaaMode: false }));
    await readE;
    expect(peekLatestFullSettings()?.hipaaMode).toBe(true);
  });

  it("drops rejected AI note edits when materializing an unsaved surface rule on a queued edit", async () => {
    invalidateFullSettingsCache();
    let liveState: Record<string, unknown> = {
      polishLevelChat: "clean",
      polishLevelEmail: "clean",
      polishLevelOther: "clean",
      autoPunctuationEnabled: true,
      contextMetadataEnabled: true,
      hipaaMode: false,
      emailSignoffName: "",
      writingStyleRules: [],
    };
    const updates: { patch: Record<string, unknown>; resolve: () => void; reject: (err: Error) => void }[] = [];
    const postMessage = vi.fn((body: unknown) => {
      if (typeof body !== "object" || body === null) return Promise.resolve("{}");
      const rec = Object.fromEntries(Object.entries(body));
      const method = typeof rec.method === "string" ? rec.method : "";
      if (method === "settings.full") return Promise.resolve(JSON.stringify(liveState));
      if (method === "smartLinks.list") return Promise.resolve("[]");
      if (method === "ai.status") {
        return Promise.resolve(
          JSON.stringify({
            dictationCleanupEnabled: true,
            resolvedDictation: { engineId: "cloud", label: "Cloud", detail: "" },
          }),
        );
      }
      if (method === "settings.update") {
        const pObj = typeof rec.params === "object" && rec.params !== null ? Object.fromEntries(Object.entries(rec.params)) : {};
        const patch = typeof pObj.patch === "object" && pObj.patch !== null ? Object.fromEntries(Object.entries(pObj.patch)) : {};
        return new Promise<string>((res, rej) => {
          updates.push({
            patch,
            resolve: () => {
              liveState = { ...liveState, ...patch };
              res(JSON.stringify(liveState));
            },
            reject: rej,
          });
        });
      }
      return Promise.resolve("{}");
    });
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    function Harness() {
      const { s, error, update } = useFullSettings();
      return createElement(
        "div",
        null,
        error ? createElement("div", { role: "alert" }, error) : null,
        createElement(WritingAdvanced, { s, onUpdate: update }),
      );
    }

    const container = document.createElement("div");
    document.body.appendChild(container);
    activeContainer = container;
    const btn = (label: string, scopeSelector = ".wsr-body") => {
      const scope = container.querySelector(scopeSelector) ?? container;
      const found = [...scope.querySelectorAll<HTMLButtonElement>("button")].find(
        (b) => b.textContent?.trim() === label,
      );
      if (!found) throw new Error(`Button "${label}" in ${scopeSelector} not found`);
      return found;
    };

    const root = createRoot(container);
    activeRoot = root;
    await act(async () => {
      root.render(createElement(Harness));
      await flushAsync();
    });

    await act(async () => {
      const head = container.querySelector<HTMLButtonElement>("#wsr-head-surface-chat");
      if (!head) throw new Error("Messages rule header missing");
      head.click();
      await flushAsync();
    });

    const noteInput = container.querySelector<HTMLInputElement>(
      'input[placeholder="e.g. Keep it punchy and casual; preserve Slack shorthands"]',
    );
    if (!noteInput) throw new Error("AI cleanup note input missing");

    await act(async () => {
      setInputValue(noteInput, "rejected note");
      noteInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    await act(async () => {
      btn("lowercase").click();
      await flushAsync();
    });
    expect(updates.length).toBe(1);

    await act(async () => {
      updates[0].reject(new Error("Note write failed"));
      await flushAsync();
    });
    expect(updates.length).toBe(2);
    const secondRules = updates[1].patch.writingStyleRules;
    const firstRaw = Array.isArray(secondRules) ? secondRules[0] : null;
    const savedSurface =
      typeof firstRaw === "object" && firstRaw !== null ? Object.fromEntries(Object.entries(firstRaw)) : {};
    expect(savedSurface.openingCase).toBe("lowercase");
    expect(savedSurface.instruction).toBe("");
    // Preview clears the rejected AI note instead of continuing to show it.
    expect(container.textContent).not.toContain("rejected note");
    expect(container.textContent).not.toContain("AI cleanup also follows");

    await act(async () => {
      updates[1].resolve();
      await flushAsync();
    });
    const persistedRules = Array.isArray(liveState.writingStyleRules) ? liveState.writingStyleRules : [];
    const persistedRaw = persistedRules[0];
    const persisted =
      typeof persistedRaw === "object" && persistedRaw !== null ? Object.fromEntries(Object.entries(persistedRaw)) : {};
    expect(persisted.openingCase).toBe("lowercase");
    expect(persisted.instruction).toBe("");
    expect(container.textContent).not.toContain("rejected note");
  });

  it("blocks dependent edits and deletes when a queued app rename rejects and clears single-note rejection preview", async () => {
    invalidateFullSettingsCache();
    let liveState: {
      polishLevelChat: string;
      polishLevelEmail: string;
      polishLevelOther: string;
      autoPunctuationEnabled: boolean;
      contextMetadataEnabled: boolean;
      hipaaMode: boolean;
      emailSignoffName: string;
      writingStyleRules: WritingStyleRule[];
      [key: string]: unknown;
    } = {
      polishLevelChat: "clean",
      polishLevelEmail: "clean",
      polishLevelOther: "clean",
      autoPunctuationEnabled: true,
      contextMetadataEnabled: true,
      hipaaMode: false,
      emailSignoffName: "",
      writingStyleRules: [
        { ...appRule("Slack", "Slack"), id: "app-slack", polishLevel: "verbatim" },
      ],
    };
    const updates: { patch: Record<string, unknown>; resolve: () => void; reject: (err: Error) => void }[] = [];
    const postMessage = vi.fn((body: unknown) => {
      if (typeof body !== "object" || body === null) return Promise.resolve("{}");
      const rec = Object.fromEntries(Object.entries(body));
      const method = typeof rec.method === "string" ? rec.method : "";
      if (method === "settings.full") return Promise.resolve(JSON.stringify(liveState));
      if (method === "smartLinks.list") return Promise.resolve("[]");
      if (method === "ai.status") {
        return Promise.resolve(
          JSON.stringify({
            dictationCleanupEnabled: true,
            resolvedDictation: { engineId: "cloud", label: "Cloud", detail: "" },
          }),
        );
      }
      if (method === "settings.update") {
        const pObj = typeof rec.params === "object" && rec.params !== null ? Object.fromEntries(Object.entries(rec.params)) : {};
        const patch = typeof pObj.patch === "object" && pObj.patch !== null ? Object.fromEntries(Object.entries(pObj.patch)) : {};
        return new Promise<string>((res, rej) => {
          updates.push({
            patch,
            resolve: () => {
              liveState = { ...liveState, ...patch };
              res(JSON.stringify(liveState));
            },
            reject: rej,
          });
        });
      }
      return Promise.resolve("{}");
    });
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    function Harness() {
      const { s, error, update } = useFullSettings();
      return createElement(
        "div",
        null,
        error ? createElement("div", { role: "alert" }, error) : null,
        createElement(WritingAdvanced, { s, onUpdate: update }),
      );
    }

    const container = document.createElement("div");
    document.body.appendChild(container);
    activeContainer = container;
    const btn = (label: string, scopeSelector = ".wsr-body") => {
      const scope = container.querySelector(scopeSelector) ?? container;
      const found = [...scope.querySelectorAll<HTMLButtonElement>("button")].find(
        (b) => b.textContent?.trim() === label,
      );
      if (!found) throw new Error(`Button "${label}" in ${scopeSelector} not found`);
      return found;
    };

    const root = createRoot(container);
    activeRoot = root;
    await act(async () => {
      root.render(createElement(Harness));
      await flushAsync();
    });

    await act(async () => {
      const head = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack");
      if (!head) throw new Error("Slack rule header missing");
      head.click();
      await flushAsync();
    });

    // Scenario A: Rename Slack -> Discord, immediately click Polished, reject rename -> Polished never hits Slack.
    const matchInput = container.querySelector<HTMLInputElement>('.wsr-body input[value="Slack"]');
    if (!matchInput) throw new Error("App or site input missing");
    await act(async () => {
      setInputValue(matchInput, "Discord");
      matchInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    await act(async () => {
      btn("Polished").click();
      await flushAsync();
    });
    expect(updates.length).toBe(1);

    await act(async () => {
      updates[0].reject(new Error("Rename rejected"));
      await flushAsync();
    });
    expect(updates.length).toBe(1);
    expect(liveState.writingStyleRules[0].appMatch).toBe("Slack");
    expect(liveState.writingStyleRules[0].polishLevel).toBe("verbatim");
    expect(container.querySelector("#wsr-head-app-slack")?.textContent).toContain("Verbatim");

    // Scenario B: Rename Slack -> Discord, immediately click Remove rule, reject rename -> Slack isn't deleted.
    const matchInput2 = container.querySelector<HTMLInputElement>('.wsr-body input[value="Slack"]');
    if (!matchInput2) throw new Error("App or site input missing after recovery");
    await act(async () => {
      setInputValue(matchInput2, "Discord");
      matchInput2.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    await act(async () => {
      btn("Remove rule").click();
      await flushAsync();
    });
    expect(updates.length).toBe(2);

    await act(async () => {
      updates[1].reject(new Error("Rename rejected"));
      await flushAsync();
    });
    expect(updates.length).toBe(2);
    expect(liveState.writingStyleRules.some((r) => r.appMatch === "Slack")).toBe(true);
    expect(container.querySelector("#wsr-head-app-slack")).not.toBeNull();

    // Scenario C: Single rejected AI note clears from live preview once the save rejects.
    await act(async () => {
      const head = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack");
      if (!head) throw new Error("Slack rule header missing before Scenario C");
      head.click();
      await flushAsync();
    });
    const noteInput = container.querySelector<HTMLInputElement>(
      'input[placeholder="e.g. Keep it punchy and casual; preserve Slack shorthands"]',
    );
    if (!noteInput) throw new Error("Note input missing in Scenario C");
    await act(async () => {
      setInputValue(noteInput, "single rejected note");
      noteInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    expect(container.textContent).toContain("Paused while the style is Verbatim.");
    // Switch Email/Clean rule? Actually check with rule on Clean first by adding Cursor or using Clean surface.
    expect(updates.length).toBe(3);
    await act(async () => {
      updates[2].reject(new Error("Single note rejected"));
      await flushAsync();
    });
    const liveNoteInput = container.querySelector<HTMLInputElement>(
      'input[placeholder="e.g. Keep it punchy and casual; preserve Slack shorthands"]',
    );
    expect(liveNoteInput?.value).toBe("");
    // Also verify on Clean Messages surface that the "AI cleanup also follows" preview clears on single rejection.
    await act(async () => {
      const chatHead = container.querySelector<HTMLButtonElement>("#wsr-head-surface-chat");
      if (!chatHead) throw new Error("Messages header missing");
      chatHead.click();
      await flushAsync();
    });
    const chatNoteInput = container.querySelector<HTMLInputElement>(
      'input[placeholder="e.g. Keep it punchy and casual; preserve Slack shorthands"]',
    );
    if (!chatNoteInput) throw new Error("Messages note input missing");
    await act(async () => {
      setInputValue(chatNoteInput, "temporary note");
      chatNoteInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    expect(container.textContent).toContain("AI cleanup also follows “temporary note”");
    expect(updates.length).toBe(4);
    await act(async () => {
      updates[3].reject(new Error("Surface note rejected"));
      await flushAsync();
    });
    expect(container.textContent).not.toContain("AI cleanup also follows");
    expect(container.textContent).not.toContain("temporary note");

    // Scenario D: Rejecting a pending rename discards in-flight text drafts on both blur and row unmount.
    await act(async () => {
      const slackHead = container.querySelector<HTMLButtonElement>("#wsr-head-app-slack");
      if (!slackHead) throw new Error("Slack header missing before Scenario D");
      slackHead.click();
      await flushAsync();
    });
    const matchInput3 = container.querySelector<HTMLInputElement>('.wsr-body input[value="Slack"]');
    if (!matchInput3) throw new Error("App or site input missing before Scenario D");
    await act(async () => {
      setInputValue(matchInput3, "Discord");
      matchInput3.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    const discordNoteInput = container.querySelector<HTMLInputElement>(
      'input[placeholder="e.g. Keep it punchy and casual; preserve Slack shorthands"]',
    );
    if (!discordNoteInput) throw new Error("Note input missing in Scenario D");
    await act(async () => {
      discordNoteInput.focus();
      setInputValue(discordNoteInput, "Discord-only note");
      await flushAsync();
    });
    expect(updates.length).toBe(5);
    // Reject the rename BEFORE the note input blurs.
    await act(async () => {
      updates[4].reject(new Error("Rename rejected before blur"));
      await flushAsync();
    });
    expect(discordNoteInput.value).toBe("");
    expect(container.textContent).not.toContain("Discord-only note");
    await act(async () => {
      discordNoteInput.blur();
      discordNoteInput.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
      await flushAsync();
    });
    expect(updates.length).toBe(5);
    expect(liveState.writingStyleRules.find((r) => r.id === "app-slack")?.instruction).toBe("");

    // Even if Slack is later renamed to Discord again, the discarded draft stays cleared.
    const matchInputAfterReject = container.querySelector<HTMLInputElement>('.wsr-body input[value="Slack"]');
    if (!matchInputAfterReject) throw new Error("App or site input missing after blur");
    await act(async () => {
      setInputValue(matchInputAfterReject, "Discord");
      matchInputAfterReject.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    expect(updates.length).toBe(6);
    await act(async () => {
      updates[5].resolve();
      await flushAsync();
    });
    expect(discordNoteInput.value).toBe("");
    await act(async () => {
      setInputValue(matchInputAfterReject, "Slack");
      matchInputAfterReject.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    expect(updates.length).toBe(7);
    await act(async () => {
      updates[6].resolve();
      await flushAsync();
    });

    // Also verify rejecting before row collapse/unmount discards the typed draft rather than saving on unmount.
    const matchInput4 = container.querySelector<HTMLInputElement>('.wsr-body input[value="Slack"]');
    if (!matchInput4) throw new Error("App or site input missing before unmount draft test");
    await act(async () => {
      setInputValue(matchInput4, "Discord");
      matchInput4.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    await act(async () => {
      setInputValue(discordNoteInput, "Discord unmount note");
      await flushAsync();
    });
    expect(updates.length).toBe(8);
    await act(async () => {
      updates[7].reject(new Error("Rename rejected before collapse"));
      await flushAsync();
    });
    await act(async () => {
      container.querySelector<HTMLButtonElement>("#wsr-head-app-slack")?.click();
      await flushAsync();
    });
    expect(updates.length).toBe(8);
    expect(liveState.writingStyleRules.find((r) => r.id === "app-slack")?.instruction).toBe("");

    // Scenario E: Queued duplicate add and duplicate rename against committed state are skipped after first write settles.
    let dupAddA!: Promise<void>;
    let dupAddB!: Promise<void>;
    let dupRename!: Promise<void>;
    await act(async () => {
      dupAddA = enqueueFullSettingsUpdate((cur) => ({
        writingStyleRules: addAppRule(cur.writingStyleRules ?? [], {
          ...appRule("Linear", "Linear"),
          id: "dup-linear-a",
        }),
      }));
      dupAddB = enqueueFullSettingsUpdate((cur) => {
        const current = cur.writingStyleRules ?? [];
        const next = addAppRule(current, {
          ...appRule("linear", "Linear"),
          id: "dup-linear-b",
        });
        return next === current ? null : { writingStyleRules: next };
      });
      const slackSnapshot: WritingStyleRule = { ...liveState.writingStyleRules[0] };
      dupRename = enqueueFullSettingsUpdate((cur) => {
        const current = cur.writingStyleRules ?? [];
        const next = patchRule(current, slackSnapshot, { appMatch: "linear" });
        return next === current ? null : { writingStyleRules: next };
      });
      await flushAsync();
    });
    expect(updates.length).toBe(9);
    await act(async () => {
      updates[8].resolve();
      await dupAddA;
      await dupAddB;
      await dupRename;
      await flushAsync();
    });
    expect(updates.length).toBe(9);
    expect(liveState.writingStyleRules.filter((r) => r.appMatch?.toLowerCase() === "linear")).toHaveLength(1);
    expect(liveState.writingStyleRules.find((r) => r.id === "app-slack")?.appMatch).toBe("Slack");
  });

  it("preserves open app-rule drafts when unrelated settings or other rules fail to save", async () => {
    invalidateFullSettingsCache();
    let liveState: {
      polishLevelChat: string;
      polishLevelEmail: string;
      polishLevelOther: string;
      autoPunctuationEnabled: boolean;
      contextMetadataEnabled: boolean;
      hipaaMode: boolean;
      emailSignoffName: string;
      writingStyleRules: WritingStyleRule[];
      [key: string]: unknown;
    } = {
      polishLevelChat: "clean",
      polishLevelEmail: "clean",
      polishLevelOther: "clean",
      autoPunctuationEnabled: true,
      contextMetadataEnabled: true,
      hipaaMode: false,
      emailSignoffName: "",
      writingStyleRules: [
        { ...appRule("Slack", "Slack"), id: "app-slack", polishLevel: "clean" },
      ],
    };
    const updates: { patch: Record<string, unknown>; resolve: () => void; reject: (err: Error) => void }[] = [];
    const postMessage = vi.fn((body: unknown) => {
      if (typeof body !== "object" || body === null) return Promise.resolve("{}");
      const rec = Object.fromEntries(Object.entries(body));
      const method = typeof rec.method === "string" ? rec.method : "";
      if (method === "settings.full") return Promise.resolve(JSON.stringify(liveState));
      if (method === "smartLinks.list") return Promise.resolve("[]");
      if (method === "ai.status") {
        return Promise.resolve(
          JSON.stringify({
            dictationCleanupEnabled: true,
            resolvedDictation: { engineId: "cloud", label: "Cloud", detail: "" },
          }),
        );
      }
      if (method === "settings.update") {
        const pObj = typeof rec.params === "object" && rec.params !== null ? Object.fromEntries(Object.entries(rec.params)) : {};
        const patch = typeof pObj.patch === "object" && pObj.patch !== null ? Object.fromEntries(Object.entries(pObj.patch)) : {};
        return new Promise<string>((res, rej) => {
          updates.push({
            patch,
            resolve: () => {
              liveState = { ...liveState, ...patch };
              res(JSON.stringify(liveState));
            },
            reject: rej,
          });
        });
      }
      return Promise.resolve("{}");
    });
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    function Harness() {
      const { s, update } = useFullSettings();
      return createElement(WritingAdvanced, { s, onUpdate: update });
    }

    const container = document.createElement("div");
    document.body.appendChild(container);
    activeContainer = container;
    const root = createRoot(container);
    activeRoot = root;

    await act(async () => {
      root.render(createElement(Harness));
      await flushAsync();
    });

    await act(async () => {
      container.querySelector<HTMLButtonElement>("#wsr-head-app-slack")?.click();
      await flushAsync();
    });

    const slackNoteInput = container.querySelector<HTMLInputElement>(
      'input[placeholder="e.g. Keep it punchy and casual; preserve Slack shorthands"]',
    );
    if (!slackNoteInput) throw new Error("Slack note input missing");

    // Defer an unrelated setting write, type a Slack note before blurring, then reject the unrelated write.
    let pendingToggle!: Promise<void>;
    await act(async () => {
      pendingToggle = enqueueFullSettingsUpdate({ autoPunctuationEnabled: false });
      slackNoteInput.focus();
      setInputValue(slackNoteInput, "Keep Slack casual");
      await flushAsync();
    });
    expect(updates.length).toBe(1);
    expect(container.textContent).toContain("AI cleanup also follows “Keep Slack casual”");

    await act(async () => {
      updates[0].reject(new Error("Punctuation save failed"));
      await pendingToggle;
      await flushAsync();
    });

    expect(slackNoteInput.value).toBe("Keep Slack casual");
    expect(container.textContent).toContain("AI cleanup also follows “Keep Slack casual”");

    // Rejecting a different rule's write also keeps the open Slack draft intact because Slack's target didn't change.
    let pendingEmailRuleEdit!: Promise<void>;
    await act(async () => {
      pendingEmailRuleEdit = enqueueFullSettingsUpdate((cur) => ({
        writingStyleRules: patchRule(
          cur.writingStyleRules ?? [],
          surfaceRule(cur.writingStyleRules ?? [], SURFACES[1]),
          { openingCase: "lowercase" },
        ),
      }));
      await flushAsync();
    });
    expect(updates.length).toBe(2);
    await act(async () => {
      updates[1].reject(new Error("Email rule save failed"));
      await pendingEmailRuleEdit;
      await flushAsync();
    });

    expect(slackNoteInput.value).toBe("Keep Slack casual");
    expect(container.textContent).toContain("AI cleanup also follows “Keep Slack casual”");

    // Blurring still commits the preserved Slack note cleanly.
    await act(async () => {
      slackNoteInput.blur();
      slackNoteInput.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
      await flushAsync();
    });
    expect(updates.length).toBe(3);
    await act(async () => {
      updates[2].resolve();
      await flushAsync();
    });
    expect(liveState.writingStyleRules.find((r) => r.id === "app-slack")?.instruction).toBe("Keep Slack casual");

    // Overlapping Email failure while renaming Slack -> Discord and typing a Discord note must keep the Discord draft.
    let pendingEmailOverlap!: Promise<void>;
    await act(async () => {
      pendingEmailOverlap = enqueueFullSettingsUpdate((cur) => ({
        writingStyleRules: patchRule(
          cur.writingStyleRules ?? [],
          surfaceRule(cur.writingStyleRules ?? [], SURFACES[1]),
          { trailingPeriod: "omit" },
        ),
      }));
      await flushAsync();
    });
    expect(updates.length).toBe(4);

    const matchInput = container.querySelector<HTMLInputElement>('.wsr-body input[value="Slack"]');
    if (!matchInput) throw new Error("Slack match input missing");
    await act(async () => {
      setInputValue(matchInput, "Discord");
      matchInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushAsync();
    });
    await act(async () => {
      slackNoteInput.focus();
      setInputValue(slackNoteInput, "Discord-only note");
      await flushAsync();
    });
    expect(updates.length).toBe(4);

    await act(async () => {
      updates[3].reject(new Error("Email overlap failed"));
      await pendingEmailOverlap;
      await flushAsync();
    });
    // The queued Slack -> Discord rename runs once the Email failure settles; draft stays intact throughout.
    expect(updates.length).toBe(5);
    expect(slackNoteInput.value).toBe("Discord-only note");
    expect(container.textContent).toContain("AI cleanup also follows “Discord-only note”");

    await act(async () => {
      updates[4].resolve();
      await flushAsync();
    });
    expect(slackNoteInput.value).toBe("Discord-only note");
    expect(container.textContent).toContain("AI cleanup also follows “Discord-only note”");

    // Blurring and collapsing (unmounting) in the same synchronous batch commits only once.
    await act(async () => {
      slackNoteInput.blur();
      slackNoteInput.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
      container.querySelector<HTMLButtonElement>("#wsr-head-app-slack")?.click();
      await flushAsync();
    });
    expect(updates.length).toBe(6);
    await act(async () => {
      updates[5].resolve();
      await flushAsync();
    });
    expect(updates.length).toBe(6);
    expect(liveState.writingStyleRules.find((r) => r.id === "app-slack")?.appMatch).toBe("Discord");
    expect(liveState.writingStyleRules.find((r) => r.id === "app-slack")?.instruction).toBe("Discord-only note");
  });

  it("accounts for engine reachability, keys, and cross-platform host parity", () => {
    const baseAI: AIStatus = {
      mode: "local_ai",
      dictationCleanupEnabled: true,
      useCLIInAuto: false,
      resolvedDictation: { engineId: "local_ai", label: "Local AI", detail: "" },
      resolvedMeetings: { engineId: "local_ai", label: "Local AI", detail: "" },
      appleIntelligence: { available: false, reason: null },
      byok: { provider: "openai", model: "gpt-4o-mini", defaultModel: "gpt-4o-mini", baseUrl: "", hasKey: false },
      localAI: { preset: "ollama", endpointUrl: "http://127.0.0.1:11434", model: "llama3.2", hasKey: false, reachable: false, detectedModels: [] },
      cli: { preferred: "auto", detected: [] },
    };

    expect(isDictationAICleanupAvailable(null)).toBeUndefined();
    expect(isDictationAICleanupAvailable(baseAI)).toBe(false);
    expect(
      isDictationAICleanupAvailable({
        ...baseAI,
        localAI: { ...baseAI.localAI, reachable: true },
      }),
    ).toBe(true);
    expect(
      isDictationAICleanupAvailable({
        ...baseAI,
        mode: "byok",
        resolvedDictation: { engineId: "byok", label: "OpenAI", detail: "" },
      }),
    ).toBe(false);
    expect(
      isDictationAICleanupAvailable({
        ...baseAI,
        mode: "byok",
        resolvedDictation: { engineId: "byok", label: "OpenAI", detail: "" },
        byok: { ...baseAI.byok, hasKey: true },
      }),
    ).toBe(true);
    expect(
      isDictationAICleanupAvailable({
        ...baseAI,
        mode: "apple",
        resolvedDictation: { engineId: "apple", label: "Apple Intelligence", detail: "" },
      }),
    ).toBe(false);
    expect(
      isDictationAICleanupAvailable({
        ...baseAI,
        resolvedDictation: { engineId: "byok", label: "OpenAI", detail: "", isAvailable: false },
        byok: { ...baseAI.byok, hasKey: true },
      }),
    ).toBe(false);

    // Cross-platform host parity with Windows (writing_style.rs) and macOS (SurfaceClassifier.swift + EmailContextSupport.swift).
    const rootDir = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");
    const rustSrc = readFileSync(resolve(rootDir, "Windows/src/text_processing/writing_style.rs"), "utf8");
    const swiftClassifierSrc = readFileSync(resolve(rootDir, "Sources/Resonant/ContextExtraction/SurfaceClassifier.swift"), "utf8");
    const swiftEmailSrc = readFileSync(resolve(rootDir, "Sources/Resonant/Support/EmailContextSupport.swift"), "utf8");
    const swiftRulesSrc = readFileSync(resolve(rootDir, "Sources/Resonant/Features/Personalization/WritingStyleRule.swift"), "utf8");
    const extractArray = (src: string, pattern: RegExp) => {
      const m = pattern.exec(src);
      if (!m) throw new Error(`Missing match for ${pattern}`);
      return [...m[1].matchAll(/"([^"]+)"/g)].map((x) => x[1]);
    };

    const rustChat = new Set(extractArray(rustSrc, /const CHAT_DOMAINS: &\[&str\] = &\[([\s\S]*?)\];/));
    const rustEmail = new Set(extractArray(rustSrc, /const EMAIL_DOMAINS: &\[&str\] = &\[([\s\S]*?)\];/));
    const swiftChat = new Set([
      ...extractArray(swiftClassifierSrc, /private static let chatHosts: Set<String> = \[([\s\S]*?)\]/),
      ...extractArray(swiftClassifierSrc, /private static let socialHosts: Set<String> = \[([\s\S]*?)\]/),
    ]);
    const swiftEmail = new Set(extractArray(swiftEmailSrc, /static let exactWebmailHosts: Set<String> = \[([\s\S]*?)\]/));

    expect(rustChat).toEqual(CHAT_HOSTS);
    expect(rustEmail).toEqual(EMAIL_HOSTS);
    expect(swiftEmail).toEqual(EMAIL_HOSTS);
    for (const host of CHAT_HOSTS) expect(swiftChat.has(host)).toBe(true);
    expect(swiftClassifierSrc).toContain("private static let emailHosts: Set<String> = EmailContextSupport.exactWebmailHosts");
    expect(swiftRulesSrc).toContain("EmailContextSupport.isBrowserApp(");

    // Effective UI classification agrees across additional email hosts, non-email paths, and browser channels.
    const emailCleanOnly = { chat: "verbatim", email: "clean", other: "verbatim" };
    for (const host of ["app.hey.com", "outlook.cloud.microsoft", "app.shortwave.com", "mail.protonmail.com", "mail.zoho.eu"]) {
      const rule = { ...appRule(host, host), instruction: "Keep formal" };
      expect(notePaused(rule, true, emailCleanOnly)).toBeNull();
    }
    const icloudRule = { ...appRule("www.icloud.com", "iCloud"), instruction: "Keep brief" };
    expect(notePaused(icloudRule, true, emailCleanOnly)).toBe("Paused on pages whose surface style is Verbatim.");
    expect(notePaused(icloudRule, true, { chat: "clean", email: "verbatim", other: "verbatim" })).toBe(
      "Paused while the style is Verbatim.",
    );
    expect(notePaused(icloudRule, true, { chat: "verbatim", email: "clean", other: "clean" })).toBeNull();

    // Parent domains cover known descendant hosts (mail.google.com, messages.google.com, teams.microsoft.com, etc.).
    const googleRule = { ...appRule("google.com", "Google"), instruction: "Keep concise" };
    expect(notePaused(googleRule, true, { chat: "verbatim", email: "polished", other: "verbatim" })).toBe(
      "Paused on pages whose surface style is Verbatim.",
    );
    expect(notePaused(googleRule, true, { chat: "clean", email: "verbatim", other: "verbatim" })).toBe(
      "Paused on pages whose surface style is Verbatim.",
    );
    expect(notePaused(googleRule, true, { chat: "verbatim", email: "verbatim", other: "verbatim" })).toBe(
      "Paused while the style is Verbatim.",
    );
    expect(notePaused(googleRule, true, { chat: "clean", email: "polished", other: "clean" })).toBeNull();

    const microsoftRule = { ...appRule("microsoft.com", "Microsoft"), instruction: "Keep crisp" };
    expect(notePaused(microsoftRule, true, { chat: "clean", email: "verbatim", other: "verbatim" })).toBe(
      "Paused on pages whose surface style is Verbatim.",
    );
    expect(notePaused(microsoftRule, true, { chat: "verbatim", email: "polished", other: "verbatim" })).toBe(
      "Paused while the style is Verbatim.",
    );
    expect(notePaused(microsoftRule, true, { chat: "clean", email: "verbatim", other: "clean" })).toBeNull();

    for (const parentDomain of ["zoho.eu", "proton.me"]) {
      const parentRule = { ...appRule(parentDomain, parentDomain), instruction: "Keep brief" };
      expect(notePaused(parentRule, true, { chat: "verbatim", email: "clean", other: "verbatim" })).toBe(
        "Paused on pages whose surface style is Verbatim.",
      );
    }

    const linearOther = { ...appRule("linear.app", "Linear"), instruction: "Use crisp bullets" };
    expect(notePaused(linearOther, true, { chat: "clean", email: "clean", other: "verbatim" })).toBe(
      "Paused while the style is Verbatim.",
    );
    const sparkOther = { ...appRule("spark.apache.org", "Spark"), instruction: "Keep code casing" };
    expect(notePaused(sparkOther, true, { chat: "clean", email: "clean", other: "verbatim" })).toBe(
      "Paused while the style is Verbatim.",
    );
    for (const browserVariant of ["Google Chrome Beta", "com.google.Chrome.beta", "Brave Nightly"]) {
      const browserRule = { ...appRule(browserVariant, browserVariant), instruction: "Keep brief" };
      expect(notePaused(browserRule, true, emailCleanOnly)).toBe("Paused on sites whose surface style is Verbatim.");
    }

    // Native macOS + Windows chat bundle IDs, exact app names, and tokens match WebUI 3-way parity.
    const rustExactChatApps = new Set(extractArray(rustSrc, /const EXACT_CHAT_APPS: &\[&str\] = &\[([\s\S]*?)\];/));
    const rustChatTokens = new Set(extractArray(rustSrc, /const CHAT_TOKENS: &\[&str\] = &\[([\s\S]*?)\];/));
    const swiftChatBundles = extractArray(swiftClassifierSrc, /private static let chatBundles: Set<String> = \[([\s\S]*?)\]/);
    const swiftChatExact = new Set(extractArray(swiftClassifierSrc, /private static let nativeChatExactApps: Set<String> = \[([\s\S]*?)\]/));
    const swiftChatTokens = new Set(extractArray(swiftClassifierSrc, /private static let nativeChatAppTokens: Set<String> = \[([\s\S]*?)\]/));

    expect(rustExactChatApps).toEqual(EXACT_CHAT_APPS);
    expect(swiftChatExact).toEqual(EXACT_CHAT_APPS);
    expect(rustChatTokens).toEqual(CHAT_APPS);
    expect(swiftChatTokens).toEqual(CHAT_APPS);

    const chatCleanOnly = { chat: "clean", email: "verbatim", other: "verbatim" };
    for (const chatId of [
      ...swiftChatBundles,
      ...swiftChatExact,
      ...swiftChatTokens,
      "Threads.exe",
      "Microsoft Teams (work or school)",
      "Slack 助手",
      "com.slack.com",
    ]) {
      const rule = { ...appRule(chatId, chatId), instruction: "Keep casual" };
      expect(notePaused(rule, true, chatCleanOnly)).toBeNull();
    }
    for (const nonChat of [
      "App X",
      "App X.exe",
      "System Messages",
      "System Messages.exe",
      "Thread Inspector",
      "Slack助手",
      "CaféSlack",
      "Ledger Live",
      "org.example.com",
      "com.example.com",
      "win.example.com",
    ]) {
      const rule = { ...appRule(nonChat, nonChat), instruction: "Keep casual" };
      expect(notePaused(rule, true, chatCleanOnly)).toBe("Paused while the style is Verbatim.");
    }
    expect(
      notePaused(
        { ...appRule("Slack助手", "Slack助手"), instruction: "Keep casual" },
        true,
        { chat: "verbatim", email: "verbatim", other: "clean" },
      ),
    ).toBeNull();
  });
});

describe("VocabularyScreen ResetLearned", () => {
  async function mountVocabWithPers(pers: PersonalizationStatus) {
    const calls: string[] = [];
    let currentPers = pers;
    const postMessage = vi.fn(async (body: unknown) => {
      const req = body as { method: string };
      calls.push(req.method);
      if (req.method === "dictionary.list") return JSON.stringify([] satisfies DictionaryEntry[]);
      if (req.method === "personalization.status") return JSON.stringify(currentPers);
      if (req.method === "personalization.reset") {
        currentPers = makePers({ eligibleHabitsCount: 0, entities: [], formatPreferences: [] });
        return JSON.stringify(currentPers);
      }
      if (req.method === "settings.full") return JSON.stringify({ autoLearnVocabularyEnabled: true });
      return JSON.stringify({});
    });
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    await act(async () => {
      root.render(createElement(VocabularyScreen));
      await flushAsync();
    });

    const clickLabel = async (label: string) => {
      const btn = [...container.querySelectorAll<HTMLButtonElement>("button")].find(
        (b) => b.textContent?.trim() === label,
      );
      if (!btn) throw new Error(`Button "${label}" not found`);
      await act(async () => {
        btn.click();
        await flushAsync();
      });
    };

    return { container, calls, clickLabel };
  }

  it("hides Reset learned when nothing has been learned", async () => {
    const { container } = await mountVocabWithPers(makePers());
    expect(container.textContent).not.toContain("Reset learned…");
  });

  it("shows Reset learned when only correction events remain", async () => {
    const eventsOnly = await mountVocabWithPers(makePers({ correctionEventsCount: 3 }));
    expect(eventsOnly.container.textContent).toContain("Reset learned…");
    expect(eventsOnly.container.textContent).not.toContain("Nothing learned yet.");
    expect(eventsOnly.container.textContent).toContain("Saved edit history can still be cleared below.");
  });

  it("shows Reset learned when only style profiles remain", async () => {
    const stylesOnly = await mountVocabWithPers(
      makePers({ styles: [{ id: "st-1", scope: "chat", evidenceCount: 2, summary: "Lowercase" }] }),
    );
    expect(stylesOnly.container.textContent).toContain("Reset learned…");
  });

  it("requires inline confirmation before calling personalization.reset", async () => {
    const { container, calls, clickLabel } = await mountVocabWithPers(
      makePers({ eligibleHabitsCount: 2 }),
    );
    expect(container.textContent).toContain("Reset learned…");

    await clickLabel("Reset learned…");
    expect(container.textContent).toContain("Entries in Your words stay.");
    expect(container.textContent).toContain("Confirm reset");
    await clickLabel("Cancel");
    expect(calls).not.toContain("personalization.reset");

    await clickLabel("Reset learned…");
    await clickLabel("Confirm reset");
    expect(calls).toContain("personalization.reset");
    expect(container.textContent).not.toContain("Reset learned…");
  });
});
