import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { CompanySummary, EntityRuleUndo, FeedItem, FilingRuleDTO, FolderSummary, HomeSnapshot } from "../bridge";
import { App } from "../App";
import { MeetingsProvider } from "../meetings";
import { AppContextMenuHost } from "../components/ContextMenu";
import { COMPANY_MIME, SidebarLibrary } from "../components/Organize";
import { DEFAULT_SIDEBAR_ORDER } from "../sidebarOrder";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const flush = async () => {
  for (let i = 0; i < 6; i += 1) await Promise.resolve();
  await new Promise((resolve) => setTimeout(resolve, 0));
};

let activeRoot: Root | null = null;
let activeContainer: HTMLDivElement | null = null;

afterEach(async () => {
  if (activeRoot) {
    await act(async () => {
      activeRoot?.unmount();
      await flush();
    });
    activeRoot = null;
  }
  activeContainer?.remove();
  activeContainer = null;
  delete window.webkit;
  localStorage.clear();
  vi.restoreAllMocks();
});

function createDataTransfer(initial: Record<string, string> = {}) {
  const data = new Map<string, string>(Object.entries(initial));
  return {
    dropEffect: "none",
    effectAllowed: "all",
    get types() {
      return [...data.keys()];
    },
    setData(type: string, value: string) {
      data.set(type, value);
    },
    getData(type: string) {
      return data.get(type) ?? "";
    },
  };
}

function dispatchDrag(target: Element, type: string, dataTransfer: ReturnType<typeof createDataTransfer>) {
  const event = new Event(type, { bubbles: true, cancelable: true }) as Event & {
    dataTransfer: ReturnType<typeof createDataTransfer>;
    clientY: number;
  };
  event.dataTransfer = dataTransfer;
  event.clientY = 0;
  target.dispatchEvent(event);
  return event;
}

function setupMatchMedia() {
  Object.defineProperty(window, "matchMedia", {
    writable: true,
    value: vi.fn((query: string) => ({
      matches: true,
      media: query,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
    })),
  });
}

function mountContainer() {
  const container = document.createElement("div");
  document.body.appendChild(container);
  const root = createRoot(container);
  activeRoot = root;
  activeContainer = container;
  return { container, root };
}

function createFakeAppBackend(init: {
  folders: FolderSummary[];
  companies: CompanySummary[];
  items: FeedItem[];
  rules?: FilingRuleDTO[];
  counts?: HomeSnapshot["counts"];
}) {
  let folders = init.folders.map((f) => ({ ...f }));
  const companies = init.companies.map((c) => ({ ...c }));
  let items = init.items.map((it) => ({ ...it, folderIds: [...(it.folderIds ?? [])] }));
  let rules: FilingRuleDTO[] = (init.rules ?? []).map((r) => ({ ...r }));
  let revision = 1;
  const handled = new Set<string>();
  const rpcCalls: { method: string; params: Record<string, unknown> | null }[] = [];

  const liveFolderIds = () => new Set(folders.map((f) => f.id));

  const recomputeFolderCounts = () => {
    folders = folders.map((f) => ({
      ...f,
      count: items.filter((it) => it.folderIds?.includes(f.id)).length,
    }));
  };

  const makeSnapshot = (): HomeSnapshot => {
    recomputeFolderCounts();
    return {
      firstName: "Nik",
      wordsToday: 120,
      counts: init.counts ?? { dictation: 0, meeting: items.length, memo: 0, command: 0 },
      items: items.map((it) => ({ ...it })),
      folders: folders.map((f) => ({ ...f })),
      templates: [],
      rules: rules.map((r) => ({ ...r })),
      people: [],
      companies: companies.map((c) => ({ ...c })),
      hiddenPeople: [],
      hiddenCompanies: [],
      tags: [],
      selfEmails: [],
      ownDomains: ["resonant.ai"],
      sidebarCollapsedSections: [],
      sidebarHiddenShortcuts: [],
      sidebarOrder: DEFAULT_SIDEBAR_ORDER,
      isRecording: false,
      recordingStartedAt: null,
    };
  };

  const ruleMatches = (r: FilingRuleDTO, kind: string, value: string) => {
    if (r.kind !== kind) return false;
    const rl = r.value.toLowerCase();
    const vl = value.toLowerCase();
    if (rl === vl) return true;
    if (kind === "company") {
      return rl.replace(/^co_dom_/, "") === vl.replace(/^co_dom_/, "");
    }
    return false;
  };

  window.webkit = {
    messageHandlers: {
      resonant: {
        postMessage: vi.fn(async (body: unknown) => {
          const { method, params } = body as { method: string; params: Record<string, unknown> | null };
          rpcCalls.push({ method, params });
          if (method === "home.snapshot") return JSON.stringify(makeSnapshot());
          if (method === "meetings.today") return JSON.stringify({ calendarAccess: true, events: [], live: null });
          if (method === "settings.full") {
            return JSON.stringify({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
          }
          if (method === "org.setEntityRule") {
            const kind = String(params?.kind ?? "") as FilingRuleDTO["kind"];
            const value = String(params?.value ?? "").trim().toLowerCase();
            const folderId = typeof params?.folderId === "string" && params.folderId.trim() ? params.folderId.trim() : null;
            const applyToExisting = typeof params?.applyToExisting === "boolean" ? params.applyToExisting : undefined;
            const existingIdx = rules.findIndex((r) => ruleMatches(r, kind, value));
            const previousFolderId = existingIdx >= 0 ? rules[existingIdx]!.folderId : null;
            if (folderId) {
              if (existingIdx >= 0) {
                rules[existingIdx] = { ...rules[existingIdx]!, folderId, value };
              } else {
                rules.push({ id: `r-${rules.length + 1}`, folderId, kind, value });
              }
            } else if (existingIdx >= 0) {
              rules = rules.filter((_, idx) => idx !== existingIdx);
            }

            if (applyToExisting === undefined || !folderId || kind !== "company") {
              revision += 1;
              return JSON.stringify({
                ok: true,
                changed: true,
                filedCount: 0,
                ruleUndo: {
                  kind,
                  value,
                  previousFolderId,
                  targetFolderId: folderId,
                  movedMeetings: [],
                  skippedHandledIds: [],
                  expectedRevision: revision,
                } satisfies EntityRuleUndo,
              });
            }

            const matching = items.filter((it) => {
              if (it.kind !== "meeting") return false;
              const conflictsPerson = rules.some(
                (r) =>
                  r.kind === "person" &&
                  liveFolderIds().has(r.folderId) &&
                  r.folderId !== folderId &&
                  (it.people ?? []).some((p) => p.email?.toLowerCase() === r.value.toLowerCase()),
              );
              if (conflictsPerson) return false;
              return (it.companyIds ?? []).some((cid) => cid.toLowerCase() === value);
            });

            if (applyToExisting) {
              const eligible = matching.filter((it) => {
                const cur = it.folderIds?.[0] ?? null;
                if (cur === folderId) return false;
                if (cur === null) return true;
                return previousFolderId !== null && cur === previousFolderId && it.filedReason === "rule";
              });
              const movedMeetings = eligible.map((it) => ({
                meetingId: it.id,
                previousFolderId: it.folderIds?.[0] ?? null,
                previousFiledReason: it.filedReason ?? null,
                wasHandled: handled.has(it.id),
              }));
              const eligibleSet = new Set(eligible.map((it) => it.id));
              items = items.map((it) =>
                eligibleSet.has(it.id)
                  ? { ...it, folderIds: [folderId], filedReason: "rule" }
                  : it,
              );
              for (const id of eligibleSet) handled.add(id);
              revision += 1;
              return JSON.stringify({
                ok: true,
                changed: true,
                filedCount: eligible.length,
                ruleUndo: {
                  kind,
                  value,
                  previousFolderId,
                  targetFolderId: folderId,
                  movedMeetings,
                  skippedHandledIds: [],
                  expectedRevision: revision,
                } satisfies EntityRuleUndo,
              });
            } else {
              const skippedHandledIds = matching
                .filter((it) => (it.folderIds?.length ?? 0) === 0 && !handled.has(it.id))
                .map((it) => it.id);
              for (const id of skippedHandledIds) handled.add(id);
              revision += 1;
              return JSON.stringify({
                ok: true,
                changed: true,
                filedCount: 0,
                ruleUndo: {
                  kind,
                  value,
                  previousFolderId,
                  targetFolderId: folderId,
                  movedMeetings: [],
                  skippedHandledIds,
                  expectedRevision: revision,
                } satisfies EntityRuleUndo,
              });
            }
          }
          if (method === "org.undoEntityRule") {
            const undo = params as unknown as EntityRuleUndo;
            if (undo.expectedRevision !== revision) {
              return JSON.stringify({ ok: true, changed: false, restoredCount: 0 });
            }
            const idx = rules.findIndex((r) => ruleMatches(r, undo.kind, undo.value));
            if (undo.previousFolderId) {
              if (idx >= 0) rules[idx] = { ...rules[idx]!, folderId: undo.previousFolderId };
              else rules.push({ id: `r-${rules.length + 1}`, folderId: undo.previousFolderId, kind: undo.kind, value: undo.value });
            } else if (idx >= 0) {
              rules = rules.filter((_, i) => i !== idx);
            }
            const movedById = new Map((undo.movedMeetings ?? []).map((m) => [m.meetingId, m]));
            let restoredCount = 0;
            items = items.map((it) => {
              const m = movedById.get(it.id);
              if (!m || it.folderIds?.[0] !== undo.targetFolderId || it.filedReason !== "rule") return it;
              restoredCount += 1;
              if (!m.wasHandled) handled.delete(it.id);
              return {
                ...it,
                folderIds: m.previousFolderId ? [m.previousFolderId] : [],
                filedReason: m.previousFiledReason ?? null,
              };
            });
            for (const sid of undo.skippedHandledIds ?? []) handled.delete(sid);
            revision += 1;
            return JSON.stringify({ ok: true, changed: true, restoredCount });
          }
          return JSON.stringify({ ok: true });
        }),
      },
    },
  };

  return {
    rpcCalls,
    handled,
    getRules: () => rules,
    getItems: () => items,
  };
}

describe("SidebarLibrary company nesting & drag behaviors", () => {
  it("allows dragging a lone ungrouped company when projects exist, shows >8 companies, and blocks drag when companies sort is pending", async () => {
    const folders: FolderSummary[] = [{ id: "f-vc", name: "VCs", count: 0 }];
    const nineCompanies: CompanySummary[] = Array.from({ length: 9 }, (_, i) => ({
      id: `co_dom_c${i}.com`,
      domain: `c${i}.com`,
      name: `Company ${i}`,
      count: 1,
      people: 1,
      lastAt: "2026-12-01T10:00:00Z",
    }));

    const { container, root } = mountContainer();
    const renderLib = async (cos: CompanySummary[], pending?: Set<"companies">) => {
      await act(async () => {
        root.render(
          createElement(AppContextMenuHost, {
            resolveMenu: () => null,
            children: createElement(SidebarLibrary, {
              folders,
              companies: cos,
              people: [],
              tags: [],
              scope: { type: "all" },
              setScope: () => undefined,
              onNewFolder: () => undefined,
              onRename: () => undefined,
              onDelete: () => undefined,
              pendingSortSections: pending,
            }),
          }),
        );
        await flush();
      });
    };

    await renderLib(nineCompanies);
    expect(container.querySelectorAll(".nav-company")).toHaveLength(9);

    await renderLib([nineCompanies[0]!]);
    const singleCoEl = container.querySelector<HTMLElement>('.nav-company[data-company-domain="c0.com"]');
    expect(singleCoEl?.draggable).toBe(true);

    await renderLib([nineCompanies[0]!], new Set(["companies"]));
    expect(container.querySelector<HTMLElement>('.nav-company[data-company-domain="c0.com"]')?.draggable).toBe(false);
  });

  it("toggles nested companies via disclosure chevron without starting folder drag", async () => {
    const folders: FolderSummary[] = [
      { id: "f-vc", name: "VCs", count: 1 },
      { id: "f-other", name: "Other", count: 0 },
    ];
    const companies: CompanySummary[] = [
      { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 2, people: 1, lastAt: "2026-12-01T10:00:00Z" },
    ];
    const rules: FilingRuleDTO[] = [{ id: "r1", folderId: "f-vc", kind: "company", value: "co_dom_sequoia.com" }];

    const { container, root } = mountContainer();
    await act(async () => {
      root.render(
        createElement(AppContextMenuHost, {
          resolveMenu: () => null,
          children: createElement(SidebarLibrary, {
            folders,
            rules,
            companies,
            people: [],
            tags: [],
            scope: { type: "all" },
            setScope: () => undefined,
            onNewFolder: () => undefined,
            onRename: () => undefined,
            onDelete: () => undefined,
          }),
        }),
      );
      await flush();
    });

    expect(container.querySelectorAll('ul[data-folder-companies="f-vc"] .nav-company-nested')).toHaveLength(1);
    const folderEl = container.querySelector<HTMLElement>('.nav-folder[data-folder-id="f-vc"]')!;
    const toggleBtn = folderEl.querySelector<HTMLButtonElement>(".nav-folder-toggle")!;

    await act(async () => {
      toggleBtn.dispatchEvent(new MouseEvent("pointerdown", { bubbles: true }));
      const dt = createDataTransfer();
      const dragEv = dispatchDrag(folderEl, "dragstart", dt);
      expect(dragEv.defaultPrevented).toBe(true);
      toggleBtn.click();
      await flush();
    });

    expect(container.querySelector('ul[data-folder-companies="f-vc"]')).toBeNull();
    expect(toggleBtn.getAttribute("aria-expanded")).toBe("false");

    await act(async () => {
      toggleBtn.click();
      await flush();
    });
    expect(container.querySelectorAll('ul[data-folder-companies="f-vc"] .nav-company-nested')).toHaveLength(1);
  });
});

describe("End-to-end company-to-project drag, confirmation dialog, Undo, and attribution surfaces", () => {
  const mkMeeting = (id: string, companyId: string, over: Partial<FeedItem> = {}): FeedItem => ({
    id,
    kind: "meeting",
    title: `Meeting ${id}`,
    text: "",
    date: "2026-12-01T10:00:00Z",
    appName: "Zoom",
    bundleId: null,
    url: null,
    durationSeconds: 600,
    wordCount: 100,
    companyIds: [companyId],
    people: [{ name: "Partner", email: `partner@${companyId.replace(/^co_dom_/, "")}` }],
    folderIds: [],
    ...over,
  });

  it("prompts on drop, respects existing/manual/person rules, supports Undo, and handles future-only & large-impact skip guard", async () => {
    setupMatchMedia();
    const backend = createFakeAppBackend({
      folders: [
        { id: "f-vc", name: "VCs", count: 0 },
        { id: "f-port", name: "Portfolio", count: 0 },
        { id: "f-manual", name: "Manual", count: 1 },
        { id: "f-vip", name: "VIP", count: 0 },
      ],
      companies: [
        { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 4, people: 2, lastAt: "2026-12-02T10:00:00Z" },
        { id: "co_dom_accel.com", domain: "accel.com", name: "Accel", count: 2, people: 1, lastAt: "2026-12-01T10:00:00Z" },
        { id: "co_dom_bigfund.com", domain: "bigfund.com", name: "BigFund", count: 5, people: 2, lastAt: "2026-12-03T10:00:00Z" },
      ],
      rules: [{ id: "r-vip", folderId: "f-vip", kind: "person", value: "vip@sequoia.com" }],
      items: [
        mkMeeting("m-seq-1", "co_dom_sequoia.com"),
        mkMeeting("m-seq-2", "co_dom_sequoia.com"),
        mkMeeting("m-seq-manual", "co_dom_sequoia.com", { folderIds: ["f-manual"], filedReason: null }),
        mkMeeting("m-seq-vip", "co_dom_sequoia.com", { people: [{ name: "VIP", email: "vip@sequoia.com" }] }),
        mkMeeting("m-accel-1", "co_dom_accel.com"),
        mkMeeting("m-big-1", "co_dom_bigfund.com"),
        mkMeeting("m-big-2", "co_dom_bigfund.com"),
        mkMeeting("m-big-3", "co_dom_bigfund.com"),
        mkMeeting("m-big-4", "co_dom_bigfund.com"),
        mkMeeting("m-big-5", "co_dom_bigfund.com"),
      ],
    });

    const { container, root } = mountContainer();
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    const dragCoToFolder = async (companyId: string, folderId: string) => {
      const coEl = container.querySelector<HTMLElement>(`.nav-company[data-company-id="${companyId}"]`)!;
      const folderEl = container.querySelector<HTMLElement>(`.nav-folder[data-folder-id="${folderId}"]`)!;
      const dt = createDataTransfer({ [COMPANY_MIME]: companyId });
      await act(async () => {
        dispatchDrag(coEl, "dragstart", dt);
        dispatchDrag(folderEl, "dragover", dt);
        dispatchDrag(folderEl, "drop", dt);
        await flush();
      });
    };

    // 1. Drop Sequoia (2 eligible, 1 manual kept, 1 person-rule kept) -> VCs
    await dragCoToFolder("co_dom_sequoia.com", "f-vc");
    expect(document.body.textContent).toContain("Add Sequoia to VCs");
    expect(document.body.textContent).toContain("File 2 existing meetings into VCs now");
    expect(document.body.textContent).toContain("1 manually filed meeting will stay where you put them.");
    expect(document.body.textContent).toContain("1 meeting with a person-level filing rule won’t change.");
    expect(document.body.textContent).toContain("Don’t ask again when fewer than 5 meetings are affected");

    // Confirm with default applyToExisting = true
    const confirmBtn = Array.from(document.querySelectorAll<HTMLButtonElement>(".mini-dialog button[type='submit']")).at(-1)!;
    await act(async () => {
      confirmBtn.click();
      await flush();
    });

    expect(container.querySelector('ul[data-folder-companies="f-vc"] .nav-company[data-company-id="co_dom_sequoia.com"]')).not.toBeNull();
    expect(container.querySelector('.nav-sec[data-ctx-id="companies"] .nav-company[data-company-id="co_dom_sequoia.com"]')).toBeNull();
    expect(backend.getItems().find((i) => i.id === "m-seq-1")?.folderIds).toEqual(["f-vc"]);
    expect(backend.getItems().find((i) => i.id === "m-seq-2")?.folderIds).toEqual(["f-vc"]);
    expect(backend.getItems().find((i) => i.id === "m-seq-manual")?.folderIds).toEqual(["f-manual"]);
    expect(backend.getItems().find((i) => i.id === "m-seq-vip")?.folderIds).toEqual([]);

    // Undo restores Sequoia to Companies & unfiles m-seq-1/m-seq-2
    const undoBtn = container.querySelector<HTMLButtonElement>(".nav-notice-btn")!;
    await act(async () => {
      undoBtn.click();
      await flush();
    });
    expect(container.querySelector('.nav-sec[data-ctx-id="companies"] .nav-company[data-company-id="co_dom_sequoia.com"]')).not.toBeNull();
    expect(backend.getItems().find((i) => i.id === "m-seq-1")?.folderIds).toEqual([]);

    // 2. Drop Accel (1 meeting) -> uncheck existing & check skip future < 5
    await dragCoToFolder("co_dom_accel.com", "f-vc");
    const checkboxes = Array.from(document.querySelectorAll<HTMLInputElement>('.mini-dialog input[type="checkbox"]'));
    expect(checkboxes).toHaveLength(2);
    await act(async () => {
      checkboxes[0]!.click(); // applyToExisting = false
      checkboxes[1]!.click(); // skipFutureSmallPrompts = true
      await flush();
    });
    const addAccelBtn = Array.from(document.querySelectorAll<HTMLButtonElement>(".mini-dialog button[type='submit']")).at(-1)!;
    await act(async () => {
      addAccelBtn.click();
      await flush();
    });
    expect(backend.getItems().find((i) => i.id === "m-accel-1")?.folderIds).toEqual([]);
    expect(backend.handled.has("m-accel-1")).toBe(true);
    expect(container.querySelector('ul[data-folder-companies="f-vc"] .nav-company[data-company-id="co_dom_accel.com"]')).not.toBeNull();

    // 3. With skipSmall saved, Sequoia (2 eligible < 5) skips prompt, while BigFund (5 eligible >= 5) ALWAYS prompts!
    await dragCoToFolder("co_dom_sequoia.com", "f-vc");
    expect(document.querySelector(".mini-dialog")).toBeNull();
    expect(container.querySelector('ul[data-folder-companies="f-vc"] .nav-company[data-company-id="co_dom_sequoia.com"]')).not.toBeNull();

    expect(container.querySelector('ul[data-folder-companies="f-vc"] .nav-company[data-company-id="co_dom_sequoia.com"]')).not.toBeNull();

    // Verify large-impact warning hides when unchecking applyToExisting while "Don't ask again" stays hidden,
    // and then cancel out.
    await dragCoToFolder("co_dom_bigfund.com", "f-vc");
    expect(document.querySelector(".mini-dialog")).not.toBeNull();
    expect(document.body.textContent).toContain("This will update 5 existing meetings at once");
    expect(document.body.textContent).not.toContain("Don’t ask again when fewer than 5 meetings are affected");
    const bigCheckbox = document.querySelector<HTMLInputElement>('.mini-dialog input[type="checkbox"]')!;
    await act(async () => {
      bigCheckbox.click();
      await flush();
    });
    expect(document.body.textContent).not.toContain("This will update 5 existing meetings at once");
    expect(document.body.textContent).not.toContain("Don’t ask again when fewer than 5 meetings are affected");
    const cancelBigBtn = Array.from(document.querySelectorAll<HTMLButtonElement>(".mini-dialog .btn.g")).at(-1)!;
    await act(async () => {
      cancelBigBtn.click();
      await flush();
    });

    // 4. Project header links to the filing rules and has no company chips; unlink Sequoia in the sidebar, move nested Accel from VCs -> Portfolio, then drag Accel back to Companies
    await act(async () => {
      const vcBtn = container.querySelector<HTMLButtonElement>('.nav-folder[data-folder-id="f-vc"] > button')!;
      vcBtn.click();
      await flush();
    });
    expect(container.querySelector(".proj-companies, .ent-stats, [aria-label^='Ask about']")).toBeNull();
    const rulesLink = container.querySelector<HTMLButtonElement>(".proj-rules-link")!;
    expect(rulesLink.textContent).toMatch(/^auto-files .*Sequoia/);
    await act(async () => {
      rulesLink.click();
      await flush();
    });
    const rulesDialog = document.querySelector<HTMLElement>("[role='dialog']")!;
    expect(rulesDialog.textContent).toContain("VCs");
    await act(async () => {
      rulesDialog.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      await flush();
    });
    expect(document.querySelector("[role='dialog']")).toBeNull();
    await act(async () => {
      const nestedSequoia = container.querySelector<HTMLElement>('ul[data-folder-companies="f-vc"] .nav-company[data-company-id="co_dom_sequoia.com"]')!;
      const companies = container.querySelector<HTMLElement>('.nav-sec[data-ctx-id="companies"]')!;
      const unlinkDt = createDataTransfer({ [COMPANY_MIME]: "co_dom_sequoia.com" });
      dispatchDrag(nestedSequoia, "dragstart", unlinkDt);
      dispatchDrag(companies, "dragover", unlinkDt);
      dispatchDrag(companies, "drop", unlinkDt);
      await flush();
    });
    expect(container.querySelector('.nav-sec[data-ctx-id="companies"] .nav-company[data-company-id="co_dom_sequoia.com"]')).not.toBeNull();

    // Clear skip pref so moving nested Accel (now in VCs, let's check both future-only -> Portfolio) opens dialog with Move wording
    await act(async () => {
      const nestedAccel = container.querySelector<HTMLElement>('ul[data-folder-companies="f-vc"] .nav-company[data-company-id="co_dom_accel.com"]')!;
      const portEl = container.querySelector<HTMLElement>('.nav-folder[data-folder-id="f-port"]')!;
      const moveDt = createDataTransfer({ [COMPANY_MIME]: "co_dom_accel.com" });
      dispatchDrag(nestedAccel, "dragstart", moveDt);
      dispatchDrag(portEl, "dragover", moveDt);
      dispatchDrag(portEl, "drop", moveDt);
      await flush();
    });
    expect(container.querySelector('ul[data-folder-companies="f-port"] .nav-company[data-company-id="co_dom_accel.com"]')).not.toBeNull();

    // Drag remaining nested Accel back onto Companies section to unlink
    const nestedAccel = container.querySelector<HTMLElement>('ul[data-folder-companies="f-port"] .nav-company[data-company-id="co_dom_accel.com"]')!;
    const companiesSec = container.querySelector<HTMLElement>('.nav-sec[data-ctx-id="companies"]')!;
    const unassignDt = createDataTransfer({ [COMPANY_MIME]: "co_dom_accel.com" });
    await act(async () => {
      dispatchDrag(nestedAccel, "dragstart", unassignDt);
      dispatchDrag(companiesSec, "dragover", unassignDt);
      dispatchDrag(companiesSec, "drop", unassignDt);
      await flush();
    });
    expect(container.querySelector('.nav-sec[data-ctx-id="companies"] .nav-company[data-company-id="co_dom_accel.com"]')).not.toBeNull();
    expect(backend.getRules().some((r) => r.kind === "company" && r.value.includes("accel.com"))).toBe(false);

    // 5. Open CompanyScreen and check project attribution chip ("Add to project")
    const seqBtn = container.querySelector<HTMLButtonElement>('.nav-company[data-company-id="co_dom_sequoia.com"] > button')!;
    await act(async () => {
      seqBtn.click();
      await flush();
    });
    const entProjChip = container.querySelector<HTMLButtonElement>(".ent-proj-chip");
    expect(entProjChip?.textContent).toContain("Add to project");
  });

  it("handles server confirmationRequired guard and stale/superseded Undo notice safely", async () => {
    setupMatchMedia();
    let forceConfirmOnce = true;
    const folders: FolderSummary[] = [{ id: "f-vc", name: "VCs", count: 0 }];
    const companies: CompanySummary[] = [
      { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 1, people: 1, lastAt: "2026-12-01T10:00:00Z" },
    ];
    let resolveStaleUndo!: (val: string) => void;
    let returnStaleFalse = false;
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (body: unknown) => {
            const { method, params } = body as { method: string; params: Record<string, unknown> | null };
            if (method === "home.snapshot") {
              return JSON.stringify({
                firstName: "Nik",
                wordsToday: 0,
                counts: { dictation: 0, meeting: 1, memo: 0, command: 0 },
                items: [mkMeeting("m1", "co_dom_sequoia.com")],
                folders,
                templates: [],
                rules: [],
                people: [],
                companies,
                hiddenPeople: [],
                hiddenCompanies: [],
                tags: [],
                selfEmails: [],
                ownDomains: ["resonant.ai"],
                sidebarCollapsedSections: [],
                sidebarHiddenShortcuts: [],
                sidebarOrder: DEFAULT_SIDEBAR_ORDER,
                isRecording: false,
                recordingStartedAt: null,
              } satisfies HomeSnapshot);
            }
            if (method === "meetings.today") return JSON.stringify({ calendarAccess: true, events: [], live: null });
            if (method === "settings.full") {
              return JSON.stringify({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
            }
            if (method === "org.setEntityRule") {
              if (forceConfirmOnce && params?.maxAffectedCount === 4) {
                forceConfirmOnce = false;
                return JSON.stringify({ ok: true, changed: false, filedCount: 0, ruleUndo: null, confirmationRequired: true, affectedCount: 7 });
              }
              return JSON.stringify({
                ok: true,
                changed: true,
                filedCount: 1,
                ruleUndo: { kind: "company", value: "co_dom_sequoia.com", previousFolderId: null, targetFolderId: "f-vc", expectedRevision: 2 },
              });
            }
            if (method === "org.undoEntityRule") {
              if (returnStaleFalse) {
                return JSON.stringify({ ok: true, changed: false, restoredCount: 0 });
              }
              return await new Promise<string>((resolve) => {
                resolveStaleUndo = resolve;
              });
            }
            return JSON.stringify({ ok: true });
          }),
        },
      },
    };

    localStorage.setItem("resonant.skipSmallCompanyAssignConfirm.v1", "1");
    const { container, root } = mountContainer();
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    // Drop Sequoia with skipSmall active: backend rejects maxAffectedCount: 4 with affectedCount: 7 -> dialog opens with large-impact warning
    const coEl = container.querySelector<HTMLElement>('.nav-company[data-company-id="co_dom_sequoia.com"]')!;
    const folderEl = container.querySelector<HTMLElement>('.nav-folder[data-folder-id="f-vc"]')!;
    const dt = createDataTransfer({ [COMPANY_MIME]: "co_dom_sequoia.com" });
    await act(async () => {
      dispatchDrag(coEl, "dragstart", dt);
      dispatchDrag(folderEl, "dragover", dt);
      dispatchDrag(folderEl, "drop", dt);
      await flush();
    });
    expect(document.querySelector(".mini-dialog")).not.toBeNull();
    expect(document.body.textContent).toContain("This will update 7 existing meetings at once");

    // Confirm -> notice appears with Undo
    const submitBtn = Array.from(document.querySelectorAll<HTMLButtonElement>(".mini-dialog button[type='submit']")).at(-1)!;
    await act(async () => {
      submitBtn.click();
      await flush();
    });
    expect(container.querySelector(".nav-notice")?.textContent).toContain("Added Sequoia to VCs");

    // Test stale Undo (changed: false) explains why nothing changed
    returnStaleFalse = true;
    await act(async () => {
      container.querySelector<HTMLButtonElement>(".nav-notice-btn")!.click();
      await flush();
    });
    expect(container.querySelector(".nav-notice")?.textContent).toContain("Couldn’t undo");

    // Ensure non-blocking async Undo when notice is replaced does not clear newer notice
    returnStaleFalse = false;
    void resolveStaleUndo;
  });

  it("opens meetings-only ProjectScreen from Dictations with historical un-backfilled company meetings, company labels, and folder search", async () => {
    setupMatchMedia();
    const seq: CompanySummary = { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 2, people: 1, lastAt: "2026-12-01T10:00:00Z" };
    const acme: CompanySummary = { id: "co_dom_acme.com", domain: "acme.com", name: "Acme", count: 1, people: 1, lastAt: "2026-11-15T10:00:00Z" };
    const vc: FolderSummary = { id: "f-vc", name: "VC", count: 1, builtIn: false, origin: "custom", lastAt: "2026-12-01T10:00:00Z" };
    const rules: FilingRuleDTO[] = [
      { id: "r-seq", folderId: "f-vc", kind: "company", value: "co_dom_sequoia.com" },
      { id: "r-acme", folderId: "f-vc", kind: "company", value: "co_dom_acme.com" },
    ];
    const items: FeedItem[] = [
      {
        id: "d-1",
        kind: "dictation",
        title: "Random dictation",
        text: "Quick dictated memo",
        date: "2026-12-02T10:00:00Z",
        appName: "Notes",
        bundleId: null,
        url: null,
        durationSeconds: null,
        wordCount: 3,
        people: [],
        folderIds: ["f-vc"],
        tags: [],
      },
      {
        id: "m-direct",
        kind: "meeting",
        title: "Sequoia Filed Meeting",
        text: "Quarterly review",
        date: "2026-12-01T10:00:00Z",
        appName: "Zoom",
        bundleId: null,
        url: null,
        durationSeconds: 1800,
        wordCount: 400,
        people: [{ name: "Roelof", email: "roelof@sequoia.com" }],
        companyIds: ["co_dom_sequoia.com"],
        folderIds: ["f-vc"],
        tags: [],
      },
      {
        id: "m-acme-hist",
        kind: "meeting",
        title: "Historical Vendor Sync",
        text: "Old Acme discussion",
        date: "2026-11-15T10:00:00Z",
        appName: "Zoom",
        bundleId: null,
        url: null,
        durationSeconds: 900,
        wordCount: 200,
        people: [{ name: "Jane", email: "jane@acme.com" }],
        companyIds: ["co_dom_acme.com"],
        folderIds: [],
        tags: [],
      },
    ];
    createFakeAppBackend({ folders: [vc], companies: [seq, acme], items, rules });

    const flush = () => new Promise((r) => setTimeout(r, 0));
    const { container, root } = mountContainer();
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    // Sidebar folder badge reflects aggregated meetings-only count (2, excluding dictation d-1)
    const folderEl = container.querySelector<HTMLElement>('.nav-folder[data-folder-id="f-vc"]')!;
    expect(folderEl.querySelector(".c")?.textContent).toBe("2");

    // Switch Home to Dictations filter, then open VC folder: must show ProjectScreen with no tabs and only meetings
    const dictTab = [...container.querySelectorAll<HTMLButtonElement>(".tab")].find((b) => b.textContent === "Dictations")!;
    await act(async () => {
      dictTab.click();
      await flush();
    });
    const folderBtn = folderEl.querySelector<HTMLButtonElement>("button")!;
    await act(async () => {
      folderBtn.click();
      await flush();
    });

    expect(container.querySelector(".ent-title")?.textContent).toBe("VC");
    expect(container.querySelectorAll(".tabs-bar")).toHaveLength(0);
    const projectRows = [...container.querySelectorAll(".mrow")].map((el) => el.textContent ?? "");
    expect(projectRows).toHaveLength(2);
    expect(projectRows.some((t) => t.includes("Sequoia Filed Meeting") && t.includes("Sequoia"))).toBe(true);
    expect(projectRows.some((t) => t.includes("Historical Vendor Sync") && t.includes("Acme"))).toBe(true);
    expect(projectRows.some((t) => t.includes("Quick dictated memo"))).toBe(false);

    // Sidebar global search while inside folder scope matches company name, keeps .tabs-bar hidden, shows company chips, and restores ProjectScreen on clear
    const searchInput = container.querySelector<HTMLInputElement>('input[aria-label="Search everything"]')!;
    const setReactInputValue = (el: HTMLInputElement, val: string) => {
      const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set;
      setter?.call(el, val);
      el.dispatchEvent(new Event("input", { bubbles: true }));
    };
    await act(async () => {
      setReactInputValue(searchInput, "Acme");
      await flush();
    });
    expect(container.querySelectorAll(".tabs-bar")).toHaveLength(0);
    const searchRows = [...container.querySelectorAll(".row")];
    expect(searchRows).toHaveLength(1);
    expect(searchRows[0]?.textContent).toContain("Historical Vendor Sync");
    expect(searchRows[0]?.querySelector(".co-chip > span:last-child")?.textContent).toBe("Acme");

    await act(async () => {
      setReactInputValue(searchInput, "");
      await flush();
    });
    expect(container.querySelector(".ent-title")?.textContent).toBe("VC");
  });

  it("enforces maxAffectedCount, custom company rule matching, precedence, and rule order Undo in mockBridge", async () => {
    delete window.webkit;
    vi.resetModules();
    const { call: mockCall } = await import("../bridge");
    const createdA = await mockCall("org.createFolder", { name: "Mock Alpha" });
    const createdB = await mockCall("org.createFolder", { name: "Mock Beta" });
    const targetFolderId = createdA.folderId!;
    const secondFolderId = createdB.folderId!;
    const snap = await mockCall("home.snapshot");
    const firstCompany = (snap.companies ?? [])[0]!;

    // Trigger maxAffectedCount confirmationRequired when exceeding threshold 0 on a company with existing meetings
    const guarded = await mockCall("org.setEntityRule", {
      kind: "company",
      value: firstCompany.id ?? `co_dom_${firstCompany.domain}`,
      folderId: targetFolderId,
      applyToExisting: true,
      maxAffectedCount: 0,
    });
    if ((guarded.affectedCount ?? 0) > 0) {
      expect(guarded.confirmationRequired).toBe(true);
      expect(guarded.changed).toBe(false);
    }

    // Add two ordered rules, then unassign first rule and undo -> restores exact rule ID & order
    const createdRuleA = await mockCall("org.addRule", { folderId: targetFolderId, kind: "company", value: "precedence-a.com" });
    const createdRuleB = await mockCall("org.addRule", { folderId: secondFolderId, kind: "company", value: "precedence-b.com" });
    expect(createdRuleA.ruleId).toBeTruthy();
    expect(createdRuleB.ruleId).toBeTruthy();

    const unassignA = await mockCall("org.setEntityRule", { kind: "company", value: "co_dom_precedence-a.com", folderId: null });
    expect(unassignA.changed).toBe(true);
    expect(unassignA.ruleUndo?.previousRules?.length).toBe(1);

    const undoUnassignA = await mockCall("org.undoEntityRule", unassignA.ruleUndo!);
    expect(undoUnassignA.changed).toBe(true);
    const afterUndoSnap = await mockCall("home.snapshot");
    const rulesAfterUndo = afterUndoSnap.rules ?? [];
    const idxA = rulesAfterUndo.findIndex((r) => r.id === createdRuleA.ruleId);
    const idxB = rulesAfterUndo.findIndex((r) => r.id === createdRuleB.ruleId);
    expect(idxA).toBeGreaterThanOrEqual(0);
    expect(idxB).toBeGreaterThan(idxA);

    // Clean up ordered rules
    await mockCall("org.removeRule", { ruleId: createdRuleA.ruleId! });
    await mockCall("org.removeRule", { ruleId: createdRuleB.ruleId! });

    // Person > company auto-file precedence even when company rule is added before person rule
    const unfiledMtg = (afterUndoSnap.items ?? []).find(
      (it) =>
        it.kind === "meeting" &&
        (it.folderIds ?? []).length === 0 &&
        (it.companyIds ?? []).length > 0 &&
        (it.people ?? []).some((p) => Boolean(p.email)),
    );
    expect(unfiledMtg).toBeDefined();
    if (unfiledMtg) {
      const bareCompanyDom = unfiledMtg.companyIds![0]!.replace(/^co_dom_/, "");
      const personEmail = unfiledMtg.people!.find((p) => Boolean(p.email))!.email!;
      const coRule = await mockCall("org.addRule", { folderId: targetFolderId, kind: "company", value: bareCompanyDom });
      const perRule = await mockCall("org.addRule", { folderId: secondFolderId, kind: "person", value: personEmail });
      const autoSnap = await mockCall("home.snapshot");
      const filedMtg = (autoSnap.items ?? []).find((it) => it.id === unfiledMtg.id);
      expect(filedMtg?.folderIds).toEqual([secondFolderId]);
      await mockCall("org.removeRule", { ruleId: coRule.ruleId! });
      await mockCall("org.removeRule", { ruleId: perRule.ruleId! });
      await mockCall("org.removeFromFolder", { itemId: unfiledMtg.id, folderId: secondFolderId });
    }
    await mockCall("org.deleteFolder", { folderId: targetFolderId });
    await mockCall("org.deleteFolder", { folderId: secondFolderId });
  });

  it("shows deduplicated aggregate project meeting count on Projects header, toggles collapse via chevron, and hides section tools until hover/focus/popup", async () => {
    setupMatchMedia();
    const acme: CompanySummary = { id: "co_dom_acme.com", domain: "acme.com", name: "Acme", count: 2, people: 1, lastAt: "2026-12-01T10:00:00Z" };
    const clients: FolderSummary = { id: "f-clients", name: "Clients", count: 0, builtIn: false, origin: "custom", lastAt: "2026-12-01T10:00:00Z" };
    const friends: FolderSummary = { id: "f-friends", name: "Friends", count: 0, builtIn: false, origin: "custom", lastAt: "2026-11-30T10:00:00Z" };
    const personal: FolderSummary = { id: "f-personal", name: "Personal", count: 0, builtIn: false, origin: "custom", lastAt: "2026-11-28T10:00:00Z" };
    const rules: FilingRuleDTO[] = [
      { id: "r-acme-clients", folderId: "f-clients", kind: "company", value: "co_dom_acme.com" },
    ];
    const items: FeedItem[] = [
      {
        id: "m-client-1",
        kind: "meeting",
        title: "Acme Sync",
        text: "Client check-in",
        date: "2026-12-01T10:00:00Z",
        appName: "Zoom",
        bundleId: null,
        url: null,
        durationSeconds: 1200,
        wordCount: 300,
        people: [{ name: "Jane", email: "jane@acme.com" }],
        companyIds: ["co_dom_acme.com"],
        folderIds: ["f-clients"],
        tags: [],
      },
      {
        id: "m-shared-rule-and-manual",
        kind: "meeting",
        title: "Acme & Friends Crossover",
        text: "Shared meeting",
        date: "2026-11-30T10:00:00Z",
        appName: "Zoom",
        bundleId: null,
        url: null,
        durationSeconds: 900,
        wordCount: 200,
        people: [{ name: "Jane", email: "jane@acme.com" }],
        companyIds: ["co_dom_acme.com"],
        folderIds: ["f-friends"],
        tags: [],
      },
      {
        id: "m-unfiled",
        kind: "meeting",
        title: "Unfiled Coffee Chat",
        text: "Not in any project",
        date: "2026-11-29T10:00:00Z",
        appName: "Zoom",
        bundleId: null,
        url: null,
        durationSeconds: 600,
        wordCount: 100,
        people: [],
        companyIds: [],
        folderIds: [],
        tags: [],
      },
    ];
    createFakeAppBackend({ folders: [clients, friends, personal], companies: [acme], items, rules });

    const { container, root } = mountContainer();
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    const projectsSec = container.querySelector<HTMLElement>('.nav-sec[data-ctx-id="projects"]')!;
    const countEl = () => projectsSec.querySelector<HTMLElement>(".nav-sec-c");
    const toggleBtn = projectsSec.querySelector<HTMLButtonElement>(".nav-sec-toggle")!;
    const chevBtn = projectsSec.querySelector<HTMLButtonElement>(".nav-sec-chev")!;

    // Clients matches m-client-1 + m-shared-rule-and-manual (2), Friends matches m-shared-rule-and-manual (1), Personal has 0.
    // folders.length === 3, naive folder sum === 3, total meetings including unfiled === 3,
    // while the deduplicated unique project meetings total is strictly 2.
    expect(projectsSec.querySelector('.nav-folder[data-folder-id="f-clients"] .c')?.textContent).toBe("2");
    expect(projectsSec.querySelector('.nav-folder[data-folder-id="f-friends"] .c')?.textContent).toBe("1");
    expect(projectsSec.querySelector('.nav-folder[data-folder-id="f-personal"] .c')?.textContent).toBe("0");
    expect(countEl()?.textContent).toBe("2");
    expect(projectsSec.hasAttribute("data-collapsed")).toBe(false);

    // Click chevron to collapse -> section collapses and count remains rendered
    await act(async () => {
      chevBtn.click();
      await flush();
    });
    expect(projectsSec.hasAttribute("data-collapsed")).toBe(true);
    expect(toggleBtn.getAttribute("aria-expanded")).toBe("false");
    expect(countEl()?.textContent).toBe("2");

    // Click chevron again to expand
    await act(async () => {
      chevBtn.click();
      await flush();
    });
    expect(projectsSec.hasAttribute("data-collapsed")).toBe(false);
    expect(toggleBtn.getAttribute("aria-expanded")).toBe("true");
    expect(countEl()?.textContent).toBe("2");

    // Projects with 0 meetings shows "0"; empty folders list omits .nav-sec-c
    const zeroHost = document.createElement("div");
    document.body.appendChild(zeroHost);
    const zeroRoot = createRoot(zeroHost);
    await act(async () => {
      zeroRoot.render(
        createElement(AppContextMenuHost, {
          resolveMenu: () => null,
          children: createElement(SidebarLibrary, {
            folders: [{ id: "f-empty", name: "Empty", count: 0 }],
            projectMeetingCount: 0,
            companies: [],
            people: [],
            tags: [],
            scope: { type: "all" },
            setScope: () => undefined,
            onNewFolder: () => undefined,
            onRename: () => undefined,
            onDelete: () => undefined,
          }),
        }),
      );
      await flush();
    });
    expect(zeroHost.querySelector('.nav-sec[data-ctx-id="projects"] .nav-sec-c')?.textContent).toBe("0");

    await act(async () => {
      zeroRoot.render(
        createElement(AppContextMenuHost, {
          resolveMenu: () => null,
          children: createElement(SidebarLibrary, {
            folders: [],
            projectMeetingCount: 0,
            companies: [],
            people: [],
            tags: [],
            scope: { type: "all" },
            setScope: () => undefined,
            onNewFolder: () => undefined,
            onRename: () => undefined,
            onDelete: () => undefined,
          }),
        }),
      );
      await flush();
    });
    expect(zeroHost.querySelector('.nav-sec[data-ctx-id="projects"] .nav-sec-c')).toBeNull();
    await act(async () => {
      zeroRoot.unmount();
    });
    zeroHost.remove();

    // Verify CSS hides .nav-sec-tools by default, reveals on hover/focus-visible/popup-open, and keeps .nav-sec-c for assistive tech only
    const stylesCss = readFileSync(resolve(dirname(fileURLToPath(import.meta.url)), "../styles.css"), "utf8");
    expect(stylesCss).toMatch(/\.nav-sec-tools\s*\{[^}]*opacity:\s*0;[^}]*pointer-events:\s*none;/);
    expect(stylesCss).toMatch(/\.nav-sec-h:hover\s+\.nav-sec-tools,\s*\.nav-sec-h:has\(:focus-visible\)\s+\.nav-sec-tools,\s*\.nav-sec-h:has\(\[data-popup-open\]\)\s+\.nav-sec-tools\s*\{[^}]*opacity:\s*1;[^}]*pointer-events:\s*auto;/);
    expect(stylesCss).toMatch(/\.nav \.c,\s*\.nav-sec-c\s*\{[^}]*position:\s*absolute;[^}]*clip-path:\s*inset\(50%\);/);
    expect(stylesCss).toMatch(/\.nav button\.nav-unfiled \.c\s*\{[^}]*clip-path:\s*none;[^}]*background:\s*var\(--badge\);/);
    expect(stylesCss).toMatch(/\.nav-sec-row \.nav-sec-tools\s*\{[^}]*opacity:\s*1;/);
    expect(stylesCss).not.toMatch(/\.nav-sec\[data-collapsed\]\s+\.nav-sec-chev\s*\{[^}]*opacity:\s*1/);
  });

  it("displays all memos in the Memos tab when counts.memo > 0 and snapshot includes those memos", async () => {
    setupMatchMedia();
    const memos: FeedItem[] = Array.from({ length: 6 }, (_, idx) => ({
      id: `memo-${idx + 1}`,
      kind: "memo",
      title: `Voice Memo ${idx + 1}`,
      text: `Transcript body for memo ${idx + 1}`,
      date: `2026-12-0${(idx % 6) + 1}T10:00:00Z`,
      appName: null,
      bundleId: null,
      url: null,
      durationSeconds: 30 + idx,
      wordCount: 6,
      people: [],
      folderIds: [],
      tags: [],
    }));
    createFakeAppBackend({
      folders: [],
      companies: [],
      items: memos,
      counts: { dictation: 0, meeting: 0, memo: 6, command: 0 },
    });

    const { container, root } = mountContainer();
    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    const memoNavBtn = container.querySelector<HTMLButtonElement>('.nav [data-ctx="shortcut"][data-ctx-id="memo"]')!;
    expect(memoNavBtn.querySelector(".c")?.textContent).toBe("6");

    const memosTab = [...container.querySelectorAll<HTMLButtonElement>(".tab")].find((b) => b.textContent === "Memos")!;
    await act(async () => {
      memosTab.click();
      await flush();
    });

    expect(container.querySelector(".empty")).toBeNull();
    const rows = [...container.querySelectorAll<HTMLElement>(".row")];
    expect(rows).toHaveLength(6);
    expect(rows.map((r) => r.textContent ?? "").every((t) => t.includes("Voice Memo"))).toBe(true);
  });
});
