// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { MergePeopleResult, PersonSummary, VoiceMergeOverviewDTO, VoiceMergeSuggestionDTO, VoiceProfileStatus } from "../bridge";
import { MergePersonPopover } from "../components/MergePersonPopover";
import { AliasPills, IdentityNoticeBanner } from "../components/PersonIdentity";
import { PersonMergeCard, PersonMergeSlot } from "../components/PersonMergeCard";
import {
  announceIdentityChange,
  clearIdentityNotice,
  clearResolvedSuggestions,
  currentSuggestionResolutionGen,
  dismissIdentityNotice,
  personAliasIdentities,
  reconcileResolvedSuggestions,
  useIdentityNotice,
} from "../personIdentity";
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
    clearResolvedSuggestions();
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
    clearResolvedSuggestions();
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

  it("morphs PersonMergeSlot in-place, survives reload to null, and never leaks onto another person's page", async () => {
    installNativeStub((method) => {
      if (method === "org.mergePeople") {
        return {
          ok: true,
          primaryKey: "alex@acme.com",
          mergedKeys: ["alex@newco.com", "alex.chen@gmail.com"],
          consumedKeys: ["alex@newco.com", "alex.chen@gmail.com"],
          undoToken: "undo-slot-1",
        };
      }
      return { ok: true };
    });

    const alexKeys = new Set(["alex@acme.com", "alex@newco.com", "alex.chen@gmail.com"]);
    const nikKeys = new Set(["nik@speedinvest.com"]);
    const sg = sampleSuggestion();

    const renderPerson = (opts: { key: string; keys: Set<string>; suggestion: VoiceMergeSuggestionDTO | null }) =>
      createElement(
        "div",
        null,
        createElement(IdentityNoticeBanner, { personKeys: opts.keys, surface: "person" }),
        createElement(PersonMergeSlot, { suggestion: opts.suggestion, personKey: opts.key, personKeys: opts.keys, compact: true, surface: "person" }),
      );

    await act(async () => {
      root.render(renderPerson({ key: "alex@acme.com", keys: alexKeys, suggestion: sg }));
    });

    const sectionBefore = host.querySelector("section.pmc");
    expect(sectionBefore).not.toBeNull();

    clickEl(buttonWithText("Merge 3 profiles"));
    await flushMicrotasks();

    const sectionAfter = host.querySelector("section.pmc");
    expect(sectionAfter).toBe(sectionBefore);
    expect(sectionAfter?.classList.contains("morphed")).toBe(true);
    expect(sectionAfter?.getAttribute("data-phase")).toBe("shown");
    expect(host.querySelector(".pm-notice")).toBeNull();
    expect(host.textContent).toContain("Merged 3 profiles into Alex Chen");
    expect(host.textContent).toContain("Undo");

    // Simulate home.snapshot reload dropping person.mergeSuggestion to null.
    await act(async () => {
      root.render(renderPerson({ key: "alex@acme.com", keys: alexKeys, suggestion: null }));
    });
    expect(host.querySelector("section.pmc.morphed")).not.toBeNull();
    expect(host.textContent).toContain("Merged 3 profiles into Alex Chen");

    // Navigate to Nik's page: zero notifications must appear there.
    await act(async () => {
      root.render(renderPerson({ key: "nik@speedinvest.com", keys: nikKeys, suggestion: null }));
    });
    expect(host.querySelector(".pmc")).toBeNull();
    expect(host.querySelector(".pm-notice")).toBeNull();
    expect(host.textContent).toBe("");

    // Navigate back to Alex: morphed completion notice is still present until dismissed/timed out.
    await act(async () => {
      root.render(renderPerson({ key: "alex@acme.com", keys: alexKeys, suggestion: null }));
    });
    expect(host.textContent).toContain("Merged 3 profiles into Alex Chen");
    expect(host.textContent).toContain("Undo");
  });

  it("scopes notice to primaryKey when merging from consumed profile and keeps rejected/other people clean", async () => {
    installNativeStub((method) => {
      if (method === "org.mergePeople") {
        return {
          ok: true,
          primaryKey: "alex@acme.com",
          mergedKeys: ["alex@newco.com"],
          consumedKeys: ["alex@newco.com"],
          undoToken: "undo-consumed-1",
        };
      }
      return { ok: true };
    });

    const renderPerson = (keys: Set<string>, key: string, suggestion: VoiceMergeSuggestionDTO | null) =>
      createElement(
        "div",
        null,
        createElement(IdentityNoticeBanner, { personKeys: keys, surface: "person" }),
        createElement(PersonMergeSlot, { suggestion, personKey: key, personKeys: keys, compact: true, surface: "person" }),
      );

    await act(async () => {
      root.render(renderPerson(new Set(["alex@newco.com"]), "alex@newco.com", sampleSuggestion()));
    });

    const boxes = [...host.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')];
    clickEl(boxes[2] ?? null); // reject alex.chen@gmail.com
    clickEl(buttonWithText("Merge 2 profiles"));
    await flushMicrotasks();

    await act(async () => {
      root.render(renderPerson(new Set(["alex@acme.com", "alex@newco.com"]), "alex@acme.com", null));
    });
    expect(host.textContent).toContain("Merged 2 profiles into Alex Chen");

    await act(async () => {
      root.render(renderPerson(new Set(["alex.chen@gmail.com"]), "alex.chen@gmail.com", null));
    });
    expect(host.textContent).toBe("");

    await act(async () => {
      root.render(renderPerson(new Set(["bob@other.com"]), "bob@other.com", null));
    });
    expect(host.textContent).toBe("");
  });

  it("scopes 'Not the same' dismissal strictly to the active person and keeps other suggestion members clean", async () => {
    installNativeStub(() => ({ ok: true }));

    const renderPerson = (key: string, keys: Set<string>, suggestion: VoiceMergeSuggestionDTO | null) =>
      createElement(
        "div",
        null,
        createElement(IdentityNoticeBanner, { personKeys: keys, surface: "person" }),
        createElement(PersonMergeSlot, { suggestion, personKey: key, personKeys: keys, compact: true, surface: "person" }),
      );

    await act(async () => {
      root.render(renderPerson("alex@acme.com", new Set(["alex@acme.com"]), sampleSuggestion()));
    });
    clickEl(buttonWithText("Not the same"));
    await flushMicrotasks();

    expect(host.querySelector("section.pmc.morphed")).not.toBeNull();
    expect(host.textContent).toContain("Kept as separate people");
    expect(host.querySelector("button.pm-undo")).toBeNull();

    await act(async () => {
      root.render(renderPerson("alex@newco.com", new Set(["alex@newco.com"]), null));
    });
    expect(host.textContent).toBe("");

    await act(async () => {
      root.render(renderPerson("nik@speedinvest.com", new Set(["nik@speedinvest.com"]), null));
    });
    expect(host.textContent).toBe("");
  });

  it("scopes manual MergePersonPopover and AliasPills inline banners to the target person", async () => {
    installNativeStub((method) => {
      if (method === "org.mergePeople") {
        return { ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com"], undoToken: "u-manual" };
      }
      if (method === "org.unmergePersonAlias") {
        return { ok: true, changed: true };
      }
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
      name: "Alex C.",
      email: "alex@newco.com",
      domain: "newco.com",
      count: 2,
      lastAt: "2026-12-09T10:00:00Z",
    };

    const alexKeys = new Set(["alex@acme.com", "alex@newco.com"]);
    const nikKeys = new Set(["nik@speedinvest.com"]);

    await act(async () => {
      root.render(
        createElement(
          "div",
          null,
          createElement(MergePersonPopover, {
            person: primary,
            allPeople: [primary, other],
            trigger: createElement("button", { type: "button" }, "Merge…"),
          }),
          createElement("div", { "data-scope": "alex" }, createElement(IdentityNoticeBanner, { personKeys: alexKeys, surface: "person" })),
          createElement("div", { "data-scope": "nik" }, createElement(IdentityNoticeBanner, { personKeys: nikKeys, surface: "person" })),
        ),
      );
    });

    const bodyBtn = (label: string) =>
      [...document.body.querySelectorAll("button")].find((b) => (b.textContent ?? "").includes(label)) ?? null;

    await act(async () => { buttonWithText("Merge…").click(); });
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
    clickEl(document.body.querySelector(".pop-merge button.mi"));
    clickEl(bodyBtn("Continue"));
    clickEl(bodyBtn("Merge 2 profiles"));
    await flushMicrotasks();

    expect(host.querySelector('[data-scope="alex"]')?.textContent).toContain("Merged 2 profiles into Alex Chen");
    expect(host.querySelector('[data-scope="nik"]')?.textContent).toBe("");

    await act(async () => {
      root.render(
        createElement(
          "div",
          null,
          createElement(AliasPills, { primaryKey: "alex@acme.com", name: "Alex Chen", aliases: ["alex@newco.com"], surface: "person" }),
          createElement("div", { "data-scope": "alex" }, createElement(IdentityNoticeBanner, { personKeys: alexKeys, surface: "person" })),
          createElement("div", { "data-scope": "split" }, createElement(IdentityNoticeBanner, { personKeys: new Set(["alex@newco.com"]), surface: "person" })),
        ),
      );
    });

    clickEl(host.querySelector('button[aria-label="Unmerge alex@newco.com"]'));
    await flushMicrotasks();

    expect(host.querySelector('[data-scope="alex"]')?.textContent).toContain("Unmerged alex@newco.com from Alex Chen");
    expect(host.querySelector('[data-scope="split"]')?.textContent).toBe("");
  });

  it("pauses auto-close on hover, collapses cleanly on dismiss, and restores card on Undo", async () => {
    vi.useFakeTimers();
    try {
      let failUndo = false;
      installNativeStub((method) => {
        if (method === "org.mergePeople") {
          return { ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com"], undoToken: "u-timer" };
        }
        if (method === "org.undoMergePeople") {
          if (failUndo) throw new Error("Disk full");
          return { ok: true, primaryKey: "alex@acme.com", restored: true };
        }
        return { ok: true };
      });

      const alexKeys = new Set(["alex@acme.com", "alex@newco.com"]);
      const nikKeys = new Set(["nik@speedinvest.com"]);
      const sg = sampleSuggestion();

      const renderAlexAndNik = (suggestion: VoiceMergeSuggestionDTO | null) =>
        createElement(
          "div",
          null,
          createElement("div", { "data-scope": "alex" },
            createElement(IdentityNoticeBanner, { personKeys: alexKeys, surface: "person" }),
            createElement(PersonMergeSlot, { suggestion, personKey: "alex@acme.com", personKeys: alexKeys, compact: true, surface: "person" }),
          ),
          createElement("div", { "data-scope": "nik" },
            createElement(IdentityNoticeBanner, { personKeys: nikKeys, surface: "person" }),
          ),
        );

      await act(async () => {
        root.render(renderAlexAndNik(sg));
      });

      clickEl(buttonWithText("Merge 3 profiles"));
      await flushMicrotasks();

      const row = host.querySelector(".pm-row");
      expect(row).not.toBeNull();
      expect(host.querySelector("section.pmc.morphed")?.getAttribute("data-phase")).toBe("shown");

      // Hover pauses timer across what would otherwise exceed 6s timeout.
      await act(async () => {
        vi.advanceTimersByTime(4_000);
        row?.dispatchEvent(new MouseEvent("mouseover", { bubbles: true }));
        vi.advanceTimersByTime(10_000);
      });
      expect(host.querySelector("section.pmc.morphed")?.getAttribute("data-phase")).toBe("shown");

      // Leaving resumes with remaining ~2s, then transitions shown -> closing -> removed.
      await act(async () => {
        row?.dispatchEvent(new MouseEvent("mouseout", { bubbles: true }));
        vi.advanceTimersByTime(1_800);
      });
      expect(host.querySelector("section.pmc.morphed")?.getAttribute("data-phase")).toBe("shown");

      await act(async () => {
        vi.advanceTimersByTime(300);
      });
      expect(host.querySelector("section.pmc.morphed")?.getAttribute("data-phase")).toBe("closing");

      await act(async () => {
        vi.advanceTimersByTime(300);
      });
      expect(host.querySelector("section.pmc.morphed")).toBeNull();

      // Test manual Dismiss closeout & failed-then-succeeded Undo restoring suggestion card.
      const dismissSg = sampleSuggestion({ id: "sg-dismiss-test" });
      await act(async () => {
        root.render(renderAlexAndNik(dismissSg));
      });
      clickEl(buttonWithText("Merge 3 profiles"));
      await flushMicrotasks();
      clickEl(host.querySelector('button[aria-label="Dismiss"]'));
      expect(host.querySelector("section.pmc.morphed")?.getAttribute("data-phase")).toBe("closing");
      await act(async () => { vi.advanceTimersByTime(300); });
      expect(host.querySelector("section.pmc.morphed")).toBeNull();

      // Fail Undo first, then Retry with the same token and restore suggestion card.
      const undoSg = sampleSuggestion({ id: "sg-undo-test" });
      await act(async () => {
        root.render(renderAlexAndNik(undoSg));
      });
      clickEl(buttonWithText("Merge 3 profiles"));
      await flushMicrotasks();

      failUndo = true;
      clickEl(buttonWithText("Undo"));
      await flushMicrotasks();
      expect(host.textContent).toContain("Disk full");

      failUndo = false;
      clickEl(buttonWithText("Retry"));
      await flushMicrotasks();

      const undoCalls = calls.filter((c) => c.method === "org.undoMergePeople");
      expect(undoCalls).toHaveLength(2);
      expect(undoCalls.map((c) => c.params)).toEqual([{ undoToken: "u-timer" }, { undoToken: "u-timer" }]);

      await act(async () => {
        root.render(renderAlexAndNik(undoSg));
      });
      const alexBox = host.querySelector('[data-scope="alex"]');
      expect(alexBox?.querySelector(".pm-notice")?.textContent).toContain("Merge undone");
      expect(alexBox?.textContent).toContain("Are Alex Chen and Alex C. the same person?");
      expect(host.querySelector('[data-scope="nik"]')?.textContent).toBe("");

      await act(async () => { vi.advanceTimersByTime(3_200); });
      expect(alexBox?.querySelector(".pm-notice")).toBeNull();
    } finally {
      vi.useRealTimers();
    }
  });

  it("keeps Settings morphed card visible after empty reload, isolates from PersonScreen, and clears only settings notices on unmount", async () => {
    let merged = false;
    const overviewBefore: VoiceMergeOverviewDTO = { suggestions: [sampleSuggestion()], voiceprints: [], contactsAuthorized: true };
    const overviewAfter: VoiceMergeOverviewDTO = { suggestions: [], voiceprints: [], contactsAuthorized: true };

    installNativeStub((method) => {
      if (method === "voice.mergeSuggestions") return merged ? overviewAfter : overviewBefore;
      if (method === "org.mergePeople") {
        merged = true;
        return { ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com"], undoToken: "u-settings" };
      }
      return { ok: true };
    });

    const alexKeys = new Set(["alex@acme.com", "alex@newco.com"]);
    await act(async () => {
      root.render(
        createElement(
          "div",
          null,
          createElement(VoiceMergeSettings, { voice: sampleVoiceStatus() }),
          createElement("div", { "data-scope": "person" },
            createElement(IdentityNoticeBanner, { personKeys: alexKeys, surface: "person" }),
            createElement(PersonMergeSlot, { suggestion: null, personKey: "alex@acme.com", personKeys: alexKeys, compact: true, surface: "person" }),
          ),
        ),
      );
    });
    await flushMicrotasks();

    clickEl(buttonWithText("Merge 3 profiles"));
    await flushMicrotasks();
    await flushMicrotasks();

    expect(host.textContent).not.toContain("Possible duplicate profiles");
    expect(host.querySelector(".vm-cards section.pmc.morphed")?.textContent).toContain("Merged 3 profiles into Alex Chen");
    expect(host.querySelector('[data-scope="person"]')?.textContent).toBe("");

    // Unmounting VoiceMergeSettings clears the settings notice...
    await act(async () => {
      root.render(createElement("div"));
    });
    function Probe() {
      const notice = useIdentityNotice();
      return createElement("span", { "data-probe": notice ? notice.label : "none" });
    }
    await act(async () => {
      root.render(createElement(Probe));
    });
    expect(host.querySelector("[data-probe]")?.getAttribute("data-probe")).toBe("none");

    // ...while unmounting VoiceMergeSettings does NOT clear an active person-scoped notice.
    await act(async () => {
      announceIdentityChange(
        { primaryKey: "alex@acme.com" },
        { label: "Merged 2 profiles into Alex Chen", personKeys: ["alex@acme.com"], surface: "person", origin: "inline" },
      );
      root.render(createElement(VoiceMergeSettings, { voice: sampleVoiceStatus() }));
    });
    await flushMicrotasks();
    await act(async () => {
      root.render(createElement(Probe));
    });
    expect(host.querySelector("[data-probe]")?.getAttribute("data-probe")).toBe("Merged 2 profiles into Alex Chen");
  });

  it("keeps Undo reachable on the initiating person when unchecking them in a partial 3-way merge (Finding 1)", async () => {
    installNativeStub((method) => {
      if (method === "org.mergePeople") {
        return {
          ok: true,
          primaryKey: "alex@newco.com",
          mergedKeys: ["alex.chen@gmail.com"],
          consumedKeys: ["alex.chen@gmail.com"],
          undoToken: "u-partial-excl",
        };
      }
      if (method === "org.undoMergePeople") {
        return { ok: true, primaryKey: "alex@newco.com", restored: true };
      }
      return { ok: true };
    });

    const alexKeys = new Set(["alex@acme.com"]);
    const newcoKeys = new Set(["alex@newco.com", "alex.chen@gmail.com"]);
    const sg = sampleSuggestion();

    const renderSlot = (key: string, keys: Set<string>, suggestion: VoiceMergeSuggestionDTO | null) =>
      createElement(
        "div",
        null,
        createElement(IdentityNoticeBanner, { personKeys: keys, surface: "person" }),
        createElement(PersonMergeSlot, { suggestion, personKey: key, personKeys: keys, compact: true, surface: "person" }),
      );

    await act(async () => {
      root.render(renderSlot("alex@acme.com", alexKeys, sg));
    });
    // Uncheck Alex Acme (initiating profile), leaving Alex NewCo + Alex Gmail.
    const boxes = [...host.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')];
    clickEl(boxes[0] ?? null);
    clickEl(buttonWithText("Merge 2 profiles"));
    await flushMicrotasks();

    // Initiating profile keeps the morphed completion card with Undo even after reload drops sg.
    await act(async () => {
      root.render(renderSlot("alex@acme.com", alexKeys, null));
    });
    expect(host.querySelector("section.pmc.morphed")?.textContent).toContain("Merged 2 profiles into Alex C.");
    expect(host.querySelector("button.pm-undo")).not.toBeNull();

    // Other people (including the new primary B/C) do not see the notice.
    await act(async () => {
      root.render(renderSlot("alex@newco.com", newcoKeys, null));
    });
    expect(host.textContent).toBe("");

    // Returning to A and clicking Undo restores the 3-way suggestion and shows scoped "Merge undone".
    await act(async () => {
      root.render(renderSlot("alex@acme.com", alexKeys, null));
    });
    clickEl(buttonWithText("Undo"));
    await flushMicrotasks();
    await act(async () => {
      root.render(renderSlot("alex@acme.com", alexKeys, sg));
    });
    expect(host.querySelector(".pm-notice")?.textContent).toContain("Merge undone");
    expect(host.textContent).toContain("Are Alex Chen and Alex C. the same person?");
  });

  it("locks in-flight Undo and keeps timer suspended across navigation remounts (Finding 2)", async () => {
    vi.useFakeTimers();
    try {
      let resolveUndo!: (val: unknown) => void;
      Object.assign(window, {
        webkit: {
          messageHandlers: {
            resonant: {
              postMessage: async (msg: { method: string; params: unknown }) => {
                calls.push({ method: msg.method, params: msg.params });
                if (msg.method === "org.mergePeople") {
                  return JSON.stringify({ ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com"], undoToken: "u-lock" });
                }
                if (msg.method === "org.undoMergePeople") {
                  const res = await new Promise((resolve) => { resolveUndo = resolve; });
                  return JSON.stringify(res);
                }
                return JSON.stringify({ ok: true });
              },
            },
          },
        },
      });

      const alexKeys = new Set(["alex@acme.com", "alex@newco.com"]);
      const nikKeys = new Set(["nik@speedinvest.com"]);
      const sg = sampleSuggestion();

      const renderSlot = (key: string, keys: Set<string>, suggestion: VoiceMergeSuggestionDTO | null) =>
        createElement(
          "div",
          null,
          createElement(IdentityNoticeBanner, { personKeys: keys, surface: "person" }),
          createElement(PersonMergeSlot, { suggestion, personKey: key, personKeys: keys, compact: true, surface: "person" }),
        );

      await act(async () => {
        root.render(renderSlot("alex@acme.com", alexKeys, sg));
      });
      clickEl(buttonWithText("Merge 3 profiles"));
      await flushMicrotasks();

      const row = host.querySelector(".pm-row");
      await act(async () => {
        row?.dispatchEvent(new MouseEvent("mouseover", { bubbles: true }));
      });
      clickEl(buttonWithText("Undo"));

      expect(buttonWithText("Undoing…").disabled).toBe(true);
      expect(host.querySelector<HTMLButtonElement>('button[aria-label="Dismiss"]')?.disabled).toBe(true);
      act(() => { dismissIdentityNotice(); });
      expect(host.querySelector("section.pmc.morphed")?.getAttribute("data-phase")).toBe("shown");
      expect(calls.filter((c) => c.method === "org.undoMergePeople")).toHaveLength(1);

      // Navigate away (unmount while hovered) and advance beyond 6s: timer must NOT expire mid-undo.
      await act(async () => {
        root.render(renderSlot("nik@speedinvest.com", nikKeys, null));
        vi.advanceTimersByTime(10_000);
      });

      // Return to Alex while Undo is still pending: Undo remains disabled and cannot double-fire.
      await act(async () => {
        root.render(renderSlot("alex@acme.com", alexKeys, null));
      });
      const undoBtn = buttonWithText("Undoing…");
      expect(undoBtn.disabled).toBe(true);
      clickEl(undoBtn);
      expect(calls.filter((c) => c.method === "org.undoMergePeople")).toHaveLength(1);

      // Settle Undo: notice transitions to "Merge undone".
      await act(async () => {
        resolveUndo({ ok: true, primaryKey: "alex@acme.com", restored: true });
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(host.querySelector(".pm-notice")?.textContent).toContain("Merge undone");
    } finally {
      vi.useRealTimers();
    }
  });

  it("blocks stale cached suggestions across remounts until reconciled or undone (Finding 3)", async () => {
    installNativeStub(() => ({ ok: true }));

    const sg = sampleSuggestion({ id: "sg-stale-guard" });
    const alexKeys = new Set(["alex@acme.com"]);
    const newcoKeys = new Set(["alex@newco.com"]);

    const renderSlot = (key: string, keys: Set<string>, suggestion: VoiceMergeSuggestionDTO | null) =>
      createElement(PersonMergeSlot, { suggestion, personKey: key, personKeys: keys, compact: true, surface: "person" });

    await act(async () => {
      root.render(renderSlot("alex@acme.com", alexKeys, sg));
    });
    const staleGen = currentSuggestionResolutionGen();
    clickEl(buttonWithText("Not the same"));
    await flushMicrotasks();

    // Opening another participant B before snapshot refresh still has stale `sg`: B must NOT render the form.
    await act(async () => {
      root.render(renderSlot("alex@newco.com", newcoKeys, sg));
    });
    expect(host.querySelector(".pmc")).toBeNull();

    // A stale in-flight snapshot (older gen) or one that still carries sg must not resurrect it.
    await act(async () => {
      reconcileResolvedSuggestions([], staleGen, "person");
      reconcileResolvedSuggestions([sg.id], currentSuggestionResolutionGen(), "person");
    });
    expect(host.querySelector(".pmc")).toBeNull();

    // Fresh snapshot dropping sg prunes the resolved ID cleanly.
    await act(async () => {
      reconcileResolvedSuggestions([], currentSuggestionResolutionGen(), "person");
    });
    await act(async () => {
      root.render(renderSlot("alex@newco.com", newcoKeys, sg));
    });
    expect(host.textContent).toContain("Are Alex Chen and Alex C. the same person?");
  });

  it("syncs countdown offset across navigation and updates duration on 1.5s resume grace (Finding 4 & 5)", async () => {
    vi.useFakeTimers();
    try {
      installNativeStub((method) => {
        if (method === "org.mergePeople") {
          return { ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com"], undoToken: "u-offset" };
        }
        return { ok: true };
      });

      const alexKeys = new Set(["alex@acme.com", "alex@newco.com"]);
      const nikKeys = new Set(["nik@speedinvest.com"]);
      const sg = sampleSuggestion();

      const renderScopedCard = (keys: Set<string>, s: VoiceMergeSuggestionDTO) =>
        createElement(PersonMergeCard, { suggestion: s, personKeys: keys, surface: "person" });

      await act(async () => {
        root.render(renderScopedCard(alexKeys, sg));
      });
      clickEl(buttonWithText("Merge 3 profiles"));
      await flushMicrotasks();

      // Advance 4s, unmount (navigate away), advance 1s, then return at 5s elapsed of 6s.
      await act(async () => {
        vi.advanceTimersByTime(4_000);
        root.render(createElement("div", null, createElement(PersonMergeSlot, { suggestion: null, personKey: "nik@speedinvest.com", personKeys: nikKeys, surface: "person" })));
      });
      await act(async () => {
        vi.advanceTimersByTime(1_000);
        root.render(renderScopedCard(alexKeys, sg));
      });

      const bar = host.querySelector<HTMLElement>(".pm-count");
      expect(bar?.style.animationDuration).toBe("6000ms");
      expect(bar?.style.animationDelay).toBe("-5000ms");

      // Hover near end (700ms elapsed -> ~300ms remaining), then leave: 1.5s resume grace resets bar to 1500ms at 0ms delay.
      const row = host.querySelector(".pm-row");
      await act(async () => {
        vi.advanceTimersByTime(700);
        row?.dispatchEvent(new MouseEvent("mouseover", { bubbles: true }));
        vi.advanceTimersByTime(2_000);
        row?.dispatchEvent(new MouseEvent("mouseout", { bubbles: true }));
      });

      const graceBar = host.querySelector<HTMLElement>(".pm-count");
      expect(graceBar?.style.animationDuration).toBe("1500ms");
      expect(graceBar?.style.animationDelay).toBe("0ms");

      // Finding 5: standalone PersonMergeCard with non-matching personKeys does NOT show Alex's card notice.
      await act(async () => {
        root.render(renderScopedCard(nikKeys, sg));
      });
      expect(host.querySelector(".pmc.morphed")).toBeNull();
    } finally {
      vi.useRealTimers();
    }
  });

  it("retains resolved suggestion suppression after notice closeout and unrelated restores", async () => {
    vi.useFakeTimers();
    try {
      installNativeStub(() => ({ ok: true }));

      const sg = sampleSuggestion({ id: "sg-close-persist" });
      const alexKeys = new Set(["alex@acme.com"]);
      const newcoKeys = new Set(["alex@newco.com"]);

      const renderSlot = (key: string, keys: Set<string>, suggestion: VoiceMergeSuggestionDTO | null) =>
        createElement(PersonMergeSlot, { suggestion, personKey: key, personKeys: keys, compact: true, surface: "person" });

      await act(async () => {
        root.render(renderSlot("alex@acme.com", alexKeys, sg));
      });
      clickEl(buttonWithText("Not the same"));
      await flushMicrotasks();
      expect(host.querySelector("section.pmc.morphed")).not.toBeNull();

      // Notice closes out completely (2.8s final + 260ms animation).
      await act(async () => {
        vi.advanceTimersByTime(3_200);
      });
      expect(host.querySelector("section.pmc")).toBeNull();

      // Opening B with a stale snapshot must still suppress sg even though the notice closed out.
      await act(async () => {
        root.render(renderSlot("alex@newco.com", newcoKeys, sg));
      });
      expect(host.querySelector(".pmc")).toBeNull();

      // An unrelated inline restore without suggestionId must not clear sg's resolution.
      await act(async () => {
        announceIdentityChange({ primaryKey: "bob@other.com", restored: true }, null);
      });
      await act(async () => {
        root.render(renderSlot("alex@newco.com", newcoKeys, sg));
      });
      expect(host.querySelector(".pmc")).toBeNull();

      // Backend snapshot reconciliation dropping sg clears it cleanly.
      await act(async () => {
        reconcileResolvedSuggestions([], currentSuggestionResolutionGen(), "person");
      });
      await act(async () => {
        root.render(renderSlot("alex@newco.com", newcoKeys, sg));
      });
      expect(host.textContent).toContain("Are Alex Chen and Alex C. the same person?");
    } finally {
      vi.useRealTimers();
    }
  });

  it("isolates person and settings suggestion resolutions symmetrically across empty refreshes", async () => {
    installNativeStub((method) => {
      if (method === "voice.mergeSuggestions") return { suggestions: [], voiceprints: [], contactsAuthorized: true };
      return { ok: true };
    });

    const sgPerson = sampleSuggestion({ id: "sg-person-origin" });
    const sgSettings = sampleSuggestion({ id: "sg-settings-origin" });
    const alexKeys = new Set(["alex@acme.com"]);
    const newcoKeys = new Set(["alex@newco.com"]);

    const renderSlot = (key: string, keys: Set<string>, suggestion: VoiceMergeSuggestionDTO | null) =>
      createElement(PersonMergeSlot, { suggestion, personKey: key, personKeys: keys, compact: true, surface: "person" });

    // Dismiss sgPerson on person surface, then receive an empty Settings overview while Home refresh is still stale.
    await act(async () => {
      root.render(renderSlot("alex@acme.com", alexKeys, sgPerson));
    });
    clickEl(buttonWithText("Not the same"));
    await flushMicrotasks();

    await act(async () => {
      root.render(createElement(VoiceMergeSettings, { voice: sampleVoiceStatus() }));
    });
    await flushMicrotasks();
    await act(async () => {
      root.render(renderSlot("alex@newco.com", newcoKeys, sgPerson));
    });
    expect(host.querySelector(".pmc")).toBeNull();

    // Conversely, resolve sgSettings in Settings, then receive an empty Home snapshot on person surface.
    await act(async () => {
      announceIdentityChange(
        {},
        { label: "Kept as separate people", surface: "settings", origin: "card", suggestionId: sgSettings.id, kind: "dismissed" },
      );
      clearIdentityNotice();
      reconcileResolvedSuggestions([], currentSuggestionResolutionGen(), "person");
      root.render(
        createElement(PersonMergeCard, { suggestion: sgSettings, surface: "settings" }),
      );
    });
    expect(host.querySelector(".pmc")).toBeNull();
  });

  it("keeps countdown animationDelay stable on ordinary rerenders", async () => {
    vi.useFakeTimers();
    try {
      installNativeStub((method) => {
        if (method === "org.mergePeople") {
          return { ok: true, primaryKey: "alex@acme.com", consumedKeys: ["alex@newco.com"], undoToken: "u-rerender" };
        }
        return { ok: true };
      });

      const alexKeys = new Set(["alex@acme.com", "alex@newco.com"]);
      const nikKeys = new Set(["nik@speedinvest.com"]);
      const sg = sampleSuggestion();

      const renderWrapped = (tag: string, key: string, keys: Set<string>, s: VoiceMergeSuggestionDTO | null) =>
        createElement("div", { "data-rerender": tag },
          createElement(PersonMergeSlot, { suggestion: s, personKey: key, personKeys: keys, compact: true, surface: "person" }),
        );

      await act(async () => {
        root.render(renderWrapped("a", "alex@acme.com", alexKeys, sg));
      });
      clickEl(buttonWithText("Merge 3 profiles"));
      await flushMicrotasks();

      const barBefore = host.querySelector<HTMLElement>(".pm-count");
      expect(barBefore?.style.animationDelay).toBe("0ms");

      // Advance 400ms and rerender the same mounted tree without unmounting.
      await act(async () => {
        vi.advanceTimersByTime(400);
        root.render(renderWrapped("b", "alex@acme.com", alexKeys, null));
      });
      const barAfterRerender = host.querySelector<HTMLElement>(".pm-count");
      expect(barAfterRerender).toBe(barBefore);
      expect(barAfterRerender?.style.animationDelay).toBe("0ms");

      // Genuine navigation away and back at 5s elapsed computes the fresh -5000ms offset.
      await act(async () => {
        root.render(renderWrapped("c", "nik@speedinvest.com", nikKeys, null));
      });
      await act(async () => {
        vi.advanceTimersByTime(4_600);
        root.render(renderWrapped("d", "alex@acme.com", alexKeys, null));
      });
      expect(host.querySelector<HTMLElement>(".pm-count")?.style.animationDelay).toBe("-5000ms");
    } finally {
      vi.useRealTimers();
    }
  });
});
