import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { DictionaryEntry, PersonalizationStatus } from "../bridge";
import { VocabularyScreen } from "../screens/Vocabulary";

type PostMessage = (body: unknown) => Promise<unknown>;
type BridgeRequest = { method: string; params: Record<string, unknown> | null };

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function makeStatus(overrides: Partial<PersonalizationStatus> = {}): PersonalizationStatus {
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

const flushAsync = async () => {
  for (let i = 0; i < 6; i += 1) {
    await Promise.resolve();
  }
  await new Promise((resolve) => setTimeout(resolve, 0));
};

let activeRoot: Root | null = null;
let activeContainer: HTMLDivElement | null = null;

async function mountVocabulary(
  handler: (req: BridgeRequest) => Promise<unknown> | unknown,
) {
  const postMessage = vi.fn<PostMessage>(async (body) => {
    const result = await handler(body as BridgeRequest);
    return JSON.stringify(result);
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

  const clickButton = async (button: HTMLButtonElement) => {
    await act(async () => {
      button.click();
      await flushAsync();
    });
  };

  return { container, postMessage, clickButton };
}

function findButton(root: Element, label: string, rowText?: string): HTMLButtonElement {
  const buttons = [...root.querySelectorAll("button")];
  const match = buttons.find((btn) => {
    if (btn.textContent?.trim() !== label) return false;
    if (!rowText) return true;
    return btn.closest(".vocab-row")?.textContent?.includes(rowText) ?? false;
  });
  if (!match) {
    throw new Error(`Button "${label}"${rowText ? ` in row "${rowText}"` : ""} not found`);
  }
  return match;
}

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
  document.body.innerHTML = "";
  vi.restoreAllMocks();
});

describe("VocabularyScreen personalization controls", () => {
  it("shows learning terms in the active list with a Not used yet badge and omits pin controls", async () => {
    const status = makeStatus({
      entities: [
        {
          id: "ent-1",
          value: "Resonant",
          type: "customTerm",
          scope: "global",
          confidence: 0.9,
          positiveCount: 3,
          negativeCount: 0,
          isUserPinned: false,
          isSuppressed: false,
          eligibility: "recognition_eligible",
        },
        {
          id: "ent-2",
          value: "FluidAudio",
          type: "customTerm",
          scope: "global",
          confidence: 0.64,
          positiveCount: 1,
          negativeCount: 0,
          isUserPinned: false,
          isSuppressed: false,
          eligibility: "learning",
        },
      ],
    });

    const mounted = await mountVocabulary(async ({ method }) => {
      if (method === "dictionary.list") return [] satisfies DictionaryEntry[];
      if (method === "personalization.status") return status;
      throw new Error(`Unexpected method ${method}`);
    });

    const termsSection = mounted.container.querySelector("#learned-terms")!;
    expect(termsSection.querySelector(".vocab-group-h")?.textContent).toBe("Words2");
    expect(termsSection.textContent).toContain("Resonant");
    expect(termsSection.textContent).toContain("FluidAudio");

    const rows = [...termsSection.querySelectorAll(".vocab-row")];
    const fluidRow = rows.find((r) => r.textContent?.includes("FluidAudio"));
    expect(fluidRow?.querySelector(".vocab-badge-muted")?.firstChild?.textContent).toBe("Not used yet");

    const buttonLabels = [...mounted.container.querySelectorAll("button")].map((b) => b.textContent?.trim());
    expect(buttonLabels).not.toContain("Pin");
    expect(buttonLabels).not.toContain("Pinned");
  });

  it("auto-expands Turned off on suppress and keeps restored learning terms visible", async () => {
    const activeAda = {
      id: "ent-ada",
      value: "Ada Lovelace",
      type: "personName",
      scope: "global",
      confidence: 0.85,
      positiveCount: 1,
      negativeCount: 0,
      isUserPinned: true,
      isSuppressed: false,
      eligibility: "prompt_eligible",
    };
    const suppressedAda = { ...activeAda, isUserPinned: false, isSuppressed: true, eligibility: "suppressed" };
    const restoredLearningAda = { ...activeAda, isUserPinned: false, isSuppressed: false, eligibility: "learning" };

    const mounted = await mountVocabulary(async ({ method, params }) => {
      if (method === "dictionary.list") return [] satisfies DictionaryEntry[];
      if (method === "personalization.status") return makeStatus({ entities: [activeAda] });
      if (method === "personalization.toggleEntity") {
        return makeStatus({
          entities: [params?.isSuppressed ? suppressedAda : restoredLearningAda],
        });
      }
      throw new Error(`Unexpected method ${method}`);
    });

    const termsSection = mounted.container.querySelector("#learned-terms")!;
    await mounted.clickButton(findButton(termsSection, "Turn off", "Ada Lovelace"));

    expect(mounted.postMessage).toHaveBeenCalledWith({
      method: "personalization.toggleEntity",
      params: { id: "ent-ada", action: "suppress", isSuppressed: true },
    });
    const disclosureToggle = termsSection.querySelector(".vocab-disclosure-toggle");
    expect(disclosureToggle?.getAttribute("aria-expanded")).toBe("true");
    expect(disclosureToggle?.textContent).toContain("Turned off (1)");
    expect(termsSection.textContent).toContain("None in use.");

    await mounted.clickButton(findButton(termsSection, "Restore", "Ada Lovelace"));

    expect(mounted.postMessage).toHaveBeenCalledWith({
      method: "personalization.toggleEntity",
      params: { id: "ent-ada", action: "suppress", isSuppressed: false },
    });
    expect(termsSection.textContent).not.toContain("None in use.");
    const activeRow = termsSection.querySelector(".vocab-row");
    expect(activeRow?.textContent).toContain("Ada Lovelace");
    expect(activeRow?.querySelector(".vocab-badge-muted")?.firstChild?.textContent).toBe("Not used yet");
  });

  it("ignores stale out-of-order toggleEntity responses", async () => {
    const ent1 = {
      id: "ent-1",
      value: "FirstTerm",
      type: "customTerm",
      scope: "global",
      confidence: 0.9,
      positiveCount: 3,
      negativeCount: 0,
      isUserPinned: false,
      isSuppressed: false,
      eligibility: "recognition_eligible",
    };
    const ent2 = {
      id: "ent-2",
      value: "SecondTerm",
      type: "customTerm",
      scope: "global",
      confidence: 0.9,
      positiveCount: 3,
      negativeCount: 0,
      isUserPinned: false,
      isSuppressed: false,
      eligibility: "recognition_eligible",
    };

    const req1 = deferred<PersonalizationStatus>();
    const req2 = deferred<PersonalizationStatus>();

    const mounted = await mountVocabulary(async ({ method, params }) => {
      if (method === "dictionary.list") return [] satisfies DictionaryEntry[];
      if (method === "personalization.status") return makeStatus({ entities: [ent1, ent2] });
      if (method === "personalization.toggleEntity") {
        return params?.id === "ent-1" ? req1.promise : req2.promise;
      }
      throw new Error(`Unexpected method ${method}`);
    });

    const termsSection = mounted.container.querySelector("#learned-terms")!;
    await act(async () => {
      findButton(termsSection, "Turn off", "FirstTerm").click();
      findButton(termsSection, "Turn off", "SecondTerm").click();
      await flushAsync();
    });

    await act(async () => {
      req2.resolve(makeStatus({
        entities: [ent1, { ...ent2, isSuppressed: true, eligibility: "suppressed" }],
      }));
      await flushAsync();
    });

    await act(async () => {
      req1.resolve(makeStatus({
        entities: [{ ...ent1, isSuppressed: true, eligibility: "suppressed" }, ent2],
      }));
      await flushAsync();
    });

    const lists = [...termsSection.querySelectorAll(".vocab-list")];
    expect(lists[0]?.textContent).toContain("FirstTerm");
    expect(lists[0]?.textContent).not.toContain("SecondTerm");
    expect(lists[1]?.textContent).toContain("SecondTerm");
    expect(lists[1]?.textContent).not.toContain("FirstTerm");
  });

  it("exposes Learned formatting rules for release users and ignores stale togglePreference responses", async () => {
    const fp1 = {
      id: "fp-1",
      category: "emailCasing",
      scope: "global",
      preferredValue: "Jane.Doe@example.com",
      confidence: 0.88,
      positiveCount: 3,
      negativeCount: 0,
      isSuppressed: false,
      eligibility: "formatter_eligible",
    };
    const fp2 = {
      id: "fp-2",
      category: "urlExpansionRevert",
      scope: "substack.com",
      preferredValue: "Substack",
      confidence: 0.5,
      positiveCount: 1,
      negativeCount: 0,
      isSuppressed: false,
      eligibility: "learning",
    };

    const req1 = deferred<PersonalizationStatus>();
    const req2 = deferred<PersonalizationStatus>();
    let phase: "normal" | "race" = "normal";

    const mounted = await mountVocabulary(async ({ method, params }) => {
      if (method === "dictionary.list") return [] satisfies DictionaryEntry[];
      if (method === "personalization.status") {
        return makeStatus({
          debugDiagnosticsAvailable: false,
          formatPreferences: [fp1, fp2],
        });
      }
      if (method === "personalization.togglePreference") {
        if (phase === "race") {
          return params?.id === "fp-1" ? req1.promise : req2.promise;
        }
        return makeStatus({
          debugDiagnosticsAvailable: false,
          formatPreferences: [
            {
              ...fp1,
              isSuppressed: Boolean(params?.isSuppressed),
              eligibility: params?.isSuppressed ? "suppressed" : "formatter_eligible",
            },
            fp2,
          ],
        });
      }
      throw new Error(`Unexpected method ${method}`);
    });

    const rulesSection = mounted.container.querySelector("#learned-formatting-rules")!;
    expect(rulesSection.querySelector(".vocab-group-h")?.textContent).toBe("Formatting2");
    expect(rulesSection.textContent).toContain("Always write Jane.Doe@example.com");
    expect(rulesSection.textContent).toContain("Write Substack, not substack.com");

    const fp2Row = [...rulesSection.querySelectorAll(".vocab-row")].find((r) =>
      r.textContent?.includes("Substack"),
    );
    expect(fp2Row?.querySelector(".vocab-badge-muted")?.firstChild?.textContent).toBe("Not used yet");

    await mounted.clickButton(findButton(rulesSection, "Turn off", "Jane.Doe@example.com"));

    expect(mounted.postMessage).toHaveBeenCalledWith({
      method: "personalization.togglePreference",
      params: { id: "fp-1", isSuppressed: true },
    });
    const disclosure = rulesSection.querySelector(".vocab-disclosure-toggle");
    expect(disclosure?.getAttribute("aria-expanded")).toBe("true");
    expect(disclosure?.textContent).toContain("Turned off (1)");
    expect(rulesSection.querySelector(".vocab-group-h")?.textContent).toBe("Formatting1");

    await mounted.clickButton(findButton(rulesSection, "Restore", "Jane.Doe@example.com"));
    expect(mounted.postMessage).toHaveBeenCalledWith({
      method: "personalization.togglePreference",
      params: { id: "fp-1", isSuppressed: false },
    });
    expect(rulesSection.querySelector(".vocab-group-h")?.textContent).toBe("Formatting2");

    phase = "race";
    await act(async () => {
      findButton(rulesSection, "Turn off", "Jane.Doe@example.com").click();
      findButton(rulesSection, "Turn off", "Substack").click();
      await flushAsync();
    });

    await act(async () => {
      req2.resolve(makeStatus({
        debugDiagnosticsAvailable: false,
        formatPreferences: [fp1, { ...fp2, isSuppressed: true, eligibility: "suppressed" }],
      }));
      await flushAsync();
    });

    await act(async () => {
      req1.resolve(makeStatus({
        debugDiagnosticsAvailable: false,
        formatPreferences: [{ ...fp1, isSuppressed: true, eligibility: "suppressed" }, fp2],
      }));
      await flushAsync();
    });

    const lists = [...rulesSection.querySelectorAll(".vocab-list")];
    expect(lists[0]?.textContent).toContain("Jane.Doe@example.com");
    expect(lists[0]?.textContent).not.toContain("Substack");
    expect(lists[1]?.textContent).toContain("Substack");
    expect(lists[1]?.textContent).not.toContain("Jane.Doe@example.com");
  });

  it("shows the auto-learn switch as unavailable (not on) when settings fail to load, and retries", async () => {
    let settingsCalls = 0;
    const mounted = await mountVocabulary(async ({ method }) => {
      if (method === "dictionary.list") return [] satisfies DictionaryEntry[];
      if (method === "personalization.status") return makeStatus();
      if (method === "settings.full") {
        settingsCalls += 1;
        if (settingsCalls === 1) throw new Error("bridge down");
        return { autoLearnVocabularyEnabled: false };
      }
      throw new Error(`Unexpected method ${method}`);
    });

    const sw = () => mounted.container.querySelector('[role="switch"]')!;
    expect(sw().getAttribute("aria-checked")).toBe("false");
    expect(mounted.container.textContent).toContain("Couldn’t load this setting.");

    await mounted.clickButton(findButton(mounted.container, "Try again"));
    expect(settingsCalls).toBe(2);
    expect(mounted.container.textContent).not.toContain("Couldn’t load this setting.");
    expect(sw().getAttribute("aria-checked")).toBe("false");
    expect(mounted.container.textContent).toContain("Off. Resonant won’t learn new words or formatting from your edits.");
  });

  it("shows turned-off matches while filtering instead of saying nothing matches", async () => {
    const entities = Array.from({ length: 9 }, (_, i) => ({
      id: `ent-${i}`,
      value: i === 0 ? "Zebrafish" : `Term${i}`,
      type: "customTerm",
      scope: "global",
      confidence: 0.9,
      positiveCount: 3,
      negativeCount: 0,
      isUserPinned: false,
      isSuppressed: i === 0,
      eligibility: i === 0 ? "suppressed" : "recognition_eligible",
    }));
    const mounted = await mountVocabulary(async ({ method }) => {
      if (method === "dictionary.list") return [] satisfies DictionaryEntry[];
      if (method === "personalization.status") return makeStatus({ entities });
      if (method === "settings.full") return { autoLearnVocabularyEnabled: true };
      throw new Error(`Unexpected method ${method}`);
    });

    const input = mounted.container.querySelector<HTMLInputElement>('input[aria-label="Filter words and rules"]')!;
    expect(input).not.toBeNull();
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
      setter.call(input, "zebra");
      input.dispatchEvent(new Event("input", { bubbles: true }));
      await flushAsync();
    });

    const termsSection = mounted.container.querySelector("#learned-terms")!;
    expect(termsSection.textContent).toContain("Zebrafish");
    expect(termsSection.textContent).toContain("Turned off (1)");
    expect(termsSection.textContent).not.toContain("No learned words match");
    expect(findButton(termsSection, "Restore", "Zebrafish")).toBeTruthy();
  });
});
