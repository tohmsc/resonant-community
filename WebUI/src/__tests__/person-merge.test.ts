// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { MergePeopleResult, PersonSummary, VoiceMergeOverviewDTO, VoiceMergeSuggestionDTO, VoiceProfileStatus } from "../bridge";
import { MergePersonPopover } from "../components/MergePersonPopover";
import { AliasPills, IdentityNoticeBanner } from "../components/PersonIdentity";
import { PersonMergeCard } from "../components/PersonMergeCard";
import { clearIdentityNotice, personAliasIdentities } from "../personIdentity";
import { VoiceMergeSettings } from "../screens/settings/VoiceMergeSettings";

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true });

let root: Root;
let host: HTMLDivElement;
let calls: { method: string; params: unknown }[];

function sampleSuggestion(overrides: Partial<VoiceMergeSuggestionDTO> = {}): VoiceMergeSuggestionDTO {
  return {
    id: "alex.chen@gmail.com|alex@acme.com|alex@newco.com",
    recommendedPrimaryKey: "alex@acme.com",
    confidence: 0.94,
    confidenceTier: "high",
    acousticSimilarity: 0.87,
    reasons: ["Voice match across 3 profiles", "Full name match (Alex Chen)"],
    members: [
      {
        key: "alex@acme.com",
        displayName: "Alex Chen",
        email: "alex@acme.com",
        hasVoiceprint: true,
        speechSeconds: 142,
        meetingCount: 1,
        isPrimaryRecommended: true,
        similarityToPrimary: null,
        aliasEmails: [],
        sampleCount: 6,
      },
      {
        key: "alex@newco.com",
        displayName: "Alex C.",
        email: "alex@newco.com",
        hasVoiceprint: true,
        speechSeconds: 68,
        meetingCount: 1,
        isPrimaryRecommended: false,
        similarityToPrimary: 0.89,
        aliasEmails: [],
        sampleCount: 3,
      },
      {
        key: "alex.chen@gmail.com",
        displayName: "Alex Chen",
        email: "alex.chen@gmail.com",
        hasVoiceprint: true,
        speechSeconds: 41,
        meetingCount: 1,
        isPrimaryRecommended: false,
        similarityToPrimary: 0.85,
        aliasEmails: [],
        sampleCount: 2,
      },
    ],
    pairwise: [
      {
        leftKey: "alex@acme.com",
        rightKey: "alex@newco.com",
        similarity: 0.89,
        lowerQuartileSimilarity: 0.84,
        zScore: 3.1,
        margin: 1.9,
        confidence: 0.94,
        rule: "Voice + 1:1 + Name",
        reasons: ["Voice similarity 89%", "Confirmed 1-on-1 segments"],
      },
    ],
    ...overrides,
  };
}

function sampleVoiceStatus(): VoiceProfileStatus {
  return {
    hasVoiceProfile: false,
    isRecording: false,
    isSaving: false,
    level: 0,
    elapsed: 0,
    progress: 0,
    canStopAndSave: false,
    minimumDuration: 4,
    errorMessage: null,
    voiceprintCount: 3,
    mergeSuggestionCount: 1,
    isVaultCorrupt: false,
    learningEnabled: true,
    saveAudioEnabled: true,
    speakerModelReady: true,
    selectedInputDeviceAvailable: true,
  };
}

function installNativeStub(handler: (method: string, params: unknown) => unknown) {
  Object.assign(window, {
    webkit: {
      messageHandlers: {
        resonant: {
          postMessage: async (msg: { method: string; params: unknown }) => {
            calls.push({ method: msg.method, params: msg.params });
            return JSON.stringify(handler(msg.method, msg.params));
          },
        },
      },
    },
  });
}

async function flushMicrotasks() {
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
}

function clickEl(el: Element | null) {
  if (!el) throw new Error("Expected element to exist for click");
  act(() => {
    el.dispatchEvent(new MouseEvent("click", { bubbles: true }));
  });
}

function buttonWithText(text: string): HTMLButtonElement {
  const hit = [...host.querySelectorAll("button")].find((b) => (b.textContent ?? "").includes(text));
  if (!hit) throw new Error(`Button containing "${text}" not found in "${host.textContent ?? ""}"`);
  return hit;
}

describe("Voice & person merge UI components", () => {
  beforeEach(() => {
    calls = [];
    clearIdentityNotice();
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);
  });

  afterEach(() => {
    act(() => {
      root.unmount();
    });
    host.remove();
    clearIdentityNotice();
    delete Object.assign(window, { webkit: undefined }).webkit;
  });

  it("supports partial 3-way merge with rejectedKeys and primary fallback", async () => {
    const mergeReply: MergePeopleResult = {
      ok: true,
      primaryKey: "alex@newco.com",
      mergedKeys: ["alex@acme.com"],
      consumedKeys: ["alex@acme.com"],
      undoToken: "undo-1",
    };
    installNativeStub((method) => {
      if (method === "org.mergePeople") return mergeReply;
      return { ok: true };
    });

    await act(async () => {
      root.render(
        createElement("div", null, createElement(PersonMergeCard, { suggestion: sampleSuggestion() }), createElement(IdentityNoticeBanner)),
      );
    });

    // Unchecking the primary profile auto-falls back primary to the next checked member,
    // and unchecking the third profile records it in rejectedKeys.
    const boxes = [...host.querySelectorAll('input[type="checkbox"]')];
    expect(boxes).toHaveLength(3);
    clickEl(boxes[0] ?? null); // uncheck alex@acme.com (was recommended primary)

    const afterUncheckPrimary = buttonWithText("Merge 2 profiles");
    expect(afterUncheckPrimary.disabled).toBe(false);
    expect(host.textContent).toContain("Keeps Alex C.");

    clickEl(boxes[0] ?? null); // re-check alex@acme.com
    clickEl(boxes[2] ?? null); // uncheck alex.chen@gmail.com

    clickEl(buttonWithText("Merge 2 profiles"));
    await flushMicrotasks();

    const mergeCall = calls.find((c) => c.method === "org.mergePeople");
    expect(mergeCall).toBeDefined();
    expect(mergeCall?.params).toEqual({
      primaryKey: "alex@newco.com",
      sourceKeys: ["alex@acme.com"],
      displayName: "Alex C.",
      rejectedKeys: ["alex.chen@gmail.com"],
    });
    expect(host.textContent).toContain("Merged 2 profiles");
    expect(host.textContent).toContain("Undo");
  });

  it("omits voice badges for Contacts-only matches, expands evidence, and handles dismiss & errors", async () => {
    const contactOnly = sampleSuggestion({
      acousticSimilarity: null,
      confidenceTier: "likely",
      reasons: ["Same contact card in Apple Contacts"],
      members: [
        {
          key: "taylor@work.com",
          displayName: "Taylor Reed",
          email: "taylor@work.com",
          hasVoiceprint: false,
          speechSeconds: 0,
          meetingCount: 2,
          isPrimaryRecommended: true,
          similarityToPrimary: null,
          aliasEmails: [],
          sampleCount: 0,
        },
        {
          key: "taylor.reed@gmail.com",
          displayName: "Taylor Reed",
          email: "taylor.reed@gmail.com",
          hasVoiceprint: false,
          speechSeconds: 0,
          meetingCount: 1,
          isPrimaryRecommended: false,
          similarityToPrimary: null,
          aliasEmails: [],
          sampleCount: 0,
        },
      ],
      pairwise: [
        {
          leftKey: "taylor@work.com",
          rightKey: "taylor.reed@gmail.com",
          similarity: null,
          lowerQuartileSimilarity: null,
          zScore: null,
          margin: null,
          confidence: 0.78,
          rule: "Contacts",
          reasons: ["Same contact card in Apple Contacts"],
        },
      ],
    });

    await act(async () => {
      root.render(createElement(PersonMergeCard, { suggestion: contactOnly, compact: true }));
    });
    expect(host.textContent).toContain("Likely match");
    expect(host.textContent).not.toContain("% voice");

    clickEl(buttonWithText("Why these match"));
    expect(host.textContent).toContain("Contacts");
    expect(host.textContent).toContain("Same contact card in Apple Contacts");
    expect(host.textContent).not.toContain("% voice");
    expect(host.textContent).not.toContain("% low");
    expect(host.textContent).not.toContain("z 0.0");

    installNativeStub((method) => {
      if (method === "org.mergePeople") return { ok: false };
      return { ok: true };
    });

    await act(async () => {
      root.render(createElement(PersonMergeCard, { key: "acoustic-sample", suggestion: sampleSuggestion() }));
    });

    clickEl(buttonWithText("Why these match"));
    expect(host.textContent).toContain("Voice + 1:1 + Name");
    expect(host.textContent).toContain("z 3.1");

    clickEl(buttonWithText("Merge 3 profiles"));
    await flushMicrotasks();
    const alert = host.querySelector('[role="alert"]');
    expect(alert?.textContent).toContain("Couldn’t merge these profiles");

    clickEl(buttonWithText("Not the same"));
    await flushMicrotasks();
    const dismissCall = calls.find((c) => c.method === "org.dismissPersonMerge");
    expect(dismissCall?.params).toEqual({
      keys: ["alex@acme.com", "alex@newco.com", "alex.chen@gmail.com"],
    });
  });

  it("renders alias pills with per-alias Unmerge and Undo re-merge banner", async () => {
    installNativeStub((method) => {
      if (method === "org.unmergePersonAlias") return { ok: true, changed: true };
      if (method === "org.mergePeople") return { ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com"] };
      return { ok: true };
    });

    await act(async () => {
      root.render(
        createElement(
          "div",
          null,
          createElement(AliasPills, {
            primaryKey: "alex@acme.com",
            name: "Alex Chen",
            aliases: ["alex@newco.com", "alex.chen@gmail.com"],
          }),
          createElement(IdentityNoticeBanner),
        ),
      );
    });

    clickEl(host.querySelector('button[aria-label="Unmerge alex@newco.com"]'));
    await flushMicrotasks();

    expect(calls.find((c) => c.method === "org.unmergePersonAlias")?.params).toEqual({
      primaryKey: "alex@acme.com",
      aliasKey: "alex@newco.com",
    });
    expect(host.textContent).toContain("Unmerged alex@newco.com from Alex Chen");

    clickEl(buttonWithText("Undo"));
    await flushMicrotasks();
    expect(calls.find((c) => c.method === "org.mergePeople")?.params).toEqual({
      primaryKey: "alex@acme.com",
      sourceKeys: ["alex@newco.com"],
    });
    expect(host.textContent).toContain("Merged alex@newco.com back");
  });

  it("loads Settings duplicate cards + learned voiceprints and refreshes on merge", async () => {
    let merged = false;
    const overviewBefore: VoiceMergeOverviewDTO = {
      suggestions: [sampleSuggestion()],
      voiceprints: [
        {
          personKey: "alex@acme.com",
          displayName: "Alex Chen",
          email: "alex@acme.com",
          aliasEmails: [],
          aliasKeys: [],
          speechSeconds: 142,
          sampleCount: 6,
          meetingCount: 1,
          lastUpdatedAt: "2026-12-10T10:00:00Z",
        },
      ],
      contactsAuthorized: true,
    };
    const overviewAfter: VoiceMergeOverviewDTO = {
      suggestions: [],
      voiceprints: [
        {
          personKey: "alex@acme.com",
          displayName: "Alex Chen",
          email: "alex@acme.com",
          aliasEmails: ["alex@newco.com"],
          aliasKeys: ["alex@newco.com"],
          speechSeconds: 210,
          sampleCount: 9,
          meetingCount: 2,
          lastUpdatedAt: "2026-12-10T10:00:00Z",
        },
      ],
      contactsAuthorized: true,
    };

    installNativeStub((method) => {
      if (method === "voice.mergeSuggestions") return merged ? overviewAfter : overviewBefore;
      if (method === "org.mergePeople") {
        merged = true;
        return { ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com", "alex.chen@gmail.com"], undoToken: "u-2" };
      }
      return { ok: true };
    });

    await act(async () => {
      root.render(createElement(VoiceMergeSettings, { voice: sampleVoiceStatus() }));
    });
    await flushMicrotasks();

    expect(host.textContent).toContain("Possible duplicate profiles");
    expect(host.textContent).toContain("Learned speaker profiles");

    clickEl(buttonWithText("Merge 3 profiles"));
    await flushMicrotasks();
    await flushMicrotasks();

    expect(host.textContent).not.toContain("Possible duplicate profiles");
    expect(host.textContent).toContain("alex@newco.com");
    expect(host.textContent).toContain("9 samples");
  });

  it("ignores 100ms recording level/progress ticks in Settings and passes displayName from MergePersonPopover", async () => {
    const emptyOverview: VoiceMergeOverviewDTO = { suggestions: [], voiceprints: [], contactsAuthorized: true };
    installNativeStub((method) => {
      if (method === "voice.mergeSuggestions") return emptyOverview;
      if (method === "org.mergePeople") {
        return { ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com"], undoToken: "u-3" };
      }
      return { ok: true };
    });

    const baseStatus = sampleVoiceStatus();
    await act(async () => {
      root.render(createElement(VoiceMergeSettings, { voice: { ...baseStatus, isRecording: true, level: 0.1, elapsed: 1.0, progress: 0.2 } }));
    });
    await flushMicrotasks();

    await act(async () => {
      root.render(createElement(VoiceMergeSettings, { voice: { ...baseStatus, isRecording: true, level: 0.8, elapsed: 1.1, progress: 0.25 } }));
    });
    await flushMicrotasks();

    expect(calls.filter((c) => c.method === "voice.mergeSuggestions")).toHaveLength(1);

    const primary: PersonSummary = {
      key: "alex@acme.com",
      name: "Alex Chen",
      email: "alex@acme.com",
      domain: "acme.com",
      count: 3,
      lastAt: "2026-12-10T10:00:00Z",
    };
    const other: PersonSummary = {
      key: "alex@newco.com",
      name: "Alex C.",
      email: "alex@newco.com",
      domain: "newco.com",
      count: 2,
      lastAt: "2026-12-09T10:00:00Z",
    };
    calls = [];
    await act(async () => {
      root.render(
        createElement(MergePersonPopover, {
          person: primary,
          allPeople: [primary, other],
          trigger: createElement("button", { type: "button" }, "Merge…"),
        }),
      );
    });

    const bodyBtn = (label: string) =>
      [...document.body.querySelectorAll("button")].find((b) => (b.textContent ?? "").includes(label)) ?? null;

    await act(async () => {
      buttonWithText("Merge…").click();
    });
    await act(async () => {
      await new Promise((r) => setTimeout(r, 0));
    });
    clickEl(document.body.querySelector(".pop-merge button.mi"));
    clickEl(bodyBtn("Continue"));
    clickEl(bodyBtn("Merge 2 profiles"));
    await flushMicrotasks();

    const mergeCall = calls.find((c) => c.method === "org.mergePeople");
    expect(mergeCall?.params).toEqual({
      primaryKey: "alex@acme.com",
      sourceKeys: ["alex@newco.com"],
      displayName: "Alex Chen",
    });
  });

  it("exposes distinct accessible names for same-named candidates and native radios in MergePersonPopover", async () => {
    const sameNames = sampleSuggestion({
      members: [
        {
          key: "alex@acme.com",
          displayName: "Alex Chen",
          email: "alex@acme.com",
          hasVoiceprint: true,
          speechSeconds: 120,
          meetingCount: 2,
          isPrimaryRecommended: true,
          similarityToPrimary: null,
          aliasEmails: [],
          sampleCount: 4,
        },
        {
          key: "alex.chen@gmail.com",
          displayName: "Alex Chen",
          email: "alex.chen@gmail.com",
          hasVoiceprint: true,
          speechSeconds: 45,
          meetingCount: 1,
          isPrimaryRecommended: false,
          similarityToPrimary: 0.87,
          aliasEmails: [],
          sampleCount: 2,
        },
        {
          key: "voice-alex-local",
          displayName: "Alex Chen",
          email: null,
          hasVoiceprint: true,
          speechSeconds: 30,
          meetingCount: 1,
          isPrimaryRecommended: false,
          similarityToPrimary: 0.82,
          aliasEmails: [],
          sampleCount: 1,
        },
      ],
    });

    await act(async () => {
      root.render(createElement(PersonMergeCard, { suggestion: sameNames }));
    });

    const cardBoxes = [...host.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')].map((el) =>
      el.getAttribute("aria-label"),
    );
    const cardRadios = [...host.querySelectorAll<HTMLInputElement>('input[type="radio"]')].map((el) =>
      el.getAttribute("aria-label"),
    );
    expect(cardBoxes).toEqual([
      "Include Alex Chen (alex@acme.com)",
      "Include Alex Chen (alex.chen@gmail.com)",
      "Include Alex Chen (voice-alex-local)",
    ]);
    expect(cardRadios).toEqual([
      "Keep Alex Chen (alex@acme.com) as primary",
      "Keep Alex Chen (alex.chen@gmail.com) as primary",
      "Keep Alex Chen (voice-alex-local) as primary",
    ]);

    installNativeStub((method) => {
      if (method === "org.mergePeople") return { ok: true, primaryKey: "alex@newco.com", consumedKeys: ["alex@acme.com"] };
      return { ok: true };
    });

    const primary: PersonSummary = {
      key: "alex@acme.com",
      name: "Alex Chen",
      email: "alex@acme.com",
      domain: "acme.com",
      count: 3,
      lastAt: "2026-12-10T10:00:00Z",
    };
    const other: PersonSummary = {
      key: "alex@newco.com",
      name: "Alex Chen",
      email: "alex@newco.com",
      domain: "newco.com",
      count: 2,
      lastAt: "2026-12-09T10:00:00Z",
    };

    await act(async () => {
      root.render(
        createElement(MergePersonPopover, {
          person: primary,
          allPeople: [primary, other],
          trigger: createElement("button", { type: "button" }, "Merge…"),
        }),
      );
    });

    const bodyBtn = (label: string) =>
      [...document.body.querySelectorAll("button")].find((b) => (b.textContent ?? "").includes(label)) ?? null;

    await act(async () => {
      buttonWithText("Merge…").click();
    });
    await act(async () => {
      await new Promise((r) => setTimeout(r, 0));
    });
    clickEl(document.body.querySelector(".pop-merge button.mi"));
    clickEl(bodyBtn("Continue"));

    const radios = [...document.body.querySelectorAll<HTMLInputElement>('.pop-merge input[type="radio"]')];
    expect(radios).toHaveLength(2);
    expect(radios[0]?.name).toBeTruthy();
    expect(radios[0]?.name).toBe(radios[1]?.name);
    expect(radios[0]?.checked).toBe(true);
    expect(radios[1]?.checked).toBe(false);

    clickEl(radios[1] ?? null);
    clickEl(bodyBtn("Merge 2 profiles"));
    await flushMicrotasks();

    const mergeCall = calls.find((c) => c.method === "org.mergePeople");
    expect(mergeCall?.params).toEqual({
      primaryKey: "alex@newco.com",
      sourceKeys: ["alex@acme.com"],
      displayName: "Alex Chen",
    });
  });

  it("renders Unmerge control for a name-only primary borrowing its alias email for display", async () => {
    installNativeStub((method) => {
      if (method === "org.unmergePersonAlias") {
        return { ok: true, changed: true };
      }
      return { ok: true };
    });

    const namePrimary: PersonSummary = {
      key: "alex chen",
      name: "Alex Chen",
      email: "alex@acme.com",
      emails: ["alex@acme.com"],
      aliasKeys: ["alex@acme.com"],
      domain: "acme.com",
      count: 2,
      lastAt: "2026-12-10T10:00:00Z",
    };

    await act(async () => {
      root.render(
        createElement(AliasPills, {
          primaryKey: namePrimary.key,
          name: namePrimary.name,
          aliases: personAliasIdentities(namePrimary),
        }),
      );
    });

    const unmergeBtn = host.querySelector<HTMLButtonElement>('button[aria-label="Unmerge alex@acme.com"]');
    expect(unmergeBtn).not.toBeNull();

    clickEl(unmergeBtn);
    await flushMicrotasks();

    expect(calls.find((c) => c.method === "org.unmergePersonAlias")?.params).toEqual({
      primaryKey: "alex chen",
      aliasKey: "alex@acme.com",
    });
  });
});
