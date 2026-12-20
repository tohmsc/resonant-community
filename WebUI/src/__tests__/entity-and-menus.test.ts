import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { Menu } from "@base-ui/react/menu";
import { call } from "../bridge";
import { AppContextMenuHost, findContextTarget, type MenuSpec, MenuSpecItems, shouldUseNativeContextMenu } from "../components/ContextMenu";
import { AddDomainPopover, CompanyPickerPopover, LinkPersonPopover, normalizeDomainInput } from "../components/LinkPersonPopover";
import { MeetingsProvider } from "../meetings";
import { computeScrollFadeFlags, MeetingOrganizePopover, SidebarLibrary } from "../components/Organize";
import {
  CompanyScreen,
  computeEntityStats,
  filterEntityMeetings,
  findOftenWithPeople,
  formatRelativeMetDate,
  formatTotalDuration,
  groupMeetingsByMonth,
  isSyntheticSummaryNoise,
  isUnfiledRecentMeeting,
  PersonScreen,
  previewLine,
  ProjectScreen,
  UnfiledScreen,
} from "../screens/Entity";
import type { CompanySummary, FeedItem, FilingRuleDTO, FolderSummary, PersonSummary } from "../bridge";

function meeting(id: string, over: Partial<FeedItem> = {}): FeedItem {
  return {
    id,
    kind: "meeting",
    title: `Meeting ${id}`,
    text: "",
    date: "2026-11-26T10:00:00Z",
    appName: "Zoom",
    bundleId: null,
    url: null,
    durationSeconds: 1800,
    wordCount: 500,
    people: [],
    tags: [],
    folderIds: [],
    suggestions: [],
    ...over,
  };
}

describe("ContextMenu targeting & native menu passthrough", () => {
  it("uses native context menus for editable fields and active selections", () => {
    const input = document.createElement("input");
    const textarea = document.createElement("textarea");
    const editable = document.createElement("div");
    editable.setAttribute("contenteditable", "true");
    const plaintextEditable = document.createElement("div");
    plaintextEditable.setAttribute("contenteditable", "plaintext-only");
    const button = document.createElement("button");
    const textSpan = document.createElement("span");
    textSpan.textContent = "Selected transcript text";
    document.body.append(input, textarea, editable, plaintextEditable, button, textSpan);

    expect(shouldUseNativeContextMenu(input, null)).toBe(true);
    expect(shouldUseNativeContextMenu(textarea, null)).toBe(true);
    expect(shouldUseNativeContextMenu(editable, null)).toBe(true);
    expect(shouldUseNativeContextMenu(plaintextEditable, null)).toBe(true);
    expect(shouldUseNativeContextMenu(button, null)).toBe(false);

    const range = document.createRange();
    range.selectNodeContents(textSpan);
    const sel = window.getSelection();
    sel?.removeAllRanges();
    sel?.addRange(range);
    expect(shouldUseNativeContextMenu(textSpan, sel)).toBe(true);
    expect(shouldUseNativeContextMenu(button, sel)).toBe(false);

    sel?.removeAllRanges();
    input.remove();
    textarea.remove();
    editable.remove();
    plaintextEditable.remove();
    button.remove();
    textSpan.remove();
  });

  it("finds nearest [data-ctx] target and returns null on blank chrome", () => {
    const wrapper = document.createElement("div");
    wrapper.innerHTML = `
      <div class="chrome">
        <div class="row" data-ctx="item" data-ctx-id="m-42">
          <span class="label">Pricing call</span>
        </div>
      </div>
    `;
    const innerLabel = wrapper.querySelector(".label")!;
    const chrome = wrapper.querySelector(".chrome")!;

    expect(findContextTarget(innerLabel)).toEqual({
      kind: "item",
      id: "m-42",
      element: wrapper.querySelector(".row"),
    });
    expect(findContextTarget(chrome)).toBeNull();
  });
});

describe("Entity stats, timeline grouping, filtering & cohorts", () => {
  const now = new Date("2026-11-28T15:00:00Z");

  it("computes meetings count, total duration, last met and first met", () => {
    const items = [
      meeting("m1", { date: "2026-11-28T10:00:00Z", durationSeconds: 2700 }),
      meeting("m2", { date: "2026-11-24T10:00:00Z", durationSeconds: 1800 }),
      meeting("m3", { date: "2026-10-05T10:00:00Z", durationSeconds: 900 }),
    ];
    const stats = computeEntityStats(items, now);
    expect(stats.meetings).toBe(3);
    expect(stats.timeMet).toBe("1h 30m");
    expect(stats.lastMet).toBe("Today");
    expect(stats.firstMet).not.toBe("—");

    expect(formatTotalDuration(0)).toBe("0m");
    expect(formatTotalDuration(45)).toBe("1m");
    expect(formatRelativeMetDate("2026-11-27T12:00:00Z", now)).toBe("Yesterday");
    expect(formatRelativeMetDate("2026-11-20T12:00:00Z", now)).toBe("8 days ago");
  });

  it("groups meetings descending by month and filters cleanly", () => {
    const items = [
      meeting("m1", { title: "Acme Intro", date: "2026-10-04T10:00:00Z", folderIds: [], hasNotes: true, hasTranscript: false }),
      meeting("m2", { title: "Acme Pricing", date: "2026-11-20T10:00:00Z", folderIds: ["f-sales"], hasNotes: false, hasTranscript: true, tags: ["deal"] }),
      meeting("m3", { title: "Acme Kickoff", date: "2026-11-02T10:00:00Z", folderIds: ["f-sales"], hasNotes: true, hasTranscript: true, people: [{ name: "Ana", email: "ana@acme.com" }] }),
    ];

    const grouped = groupMeetingsByMonth(items, now);
    expect(grouped.map((g) => g.key)).toEqual(["2026-11", "2026-10"]);
    expect(grouped.map((g) => g.label)).toEqual(["November", "October"]);
    expect(groupMeetingsByMonth(items, new Date("2027-02-01T10:00:00Z")).map((g) => g.label)).toEqual(["November 2026", "October 2026"]);
    expect(grouped[0]!.items.map((i) => i.id)).toEqual(["m2", "m3"]);

    expect(filterEntityMeetings(items, { query: "", projectFilter: "__unfiled", withNotes: false, withTranscript: false }).map((i) => i.id)).toEqual(["m1"]);
    expect(filterEntityMeetings(items, { query: "", projectFilter: "f-sales", withNotes: true, withTranscript: true }).map((i) => i.id)).toEqual(["m3"]);
    expect(filterEntityMeetings(items, { query: "#deal", projectFilter: "", withNotes: false, withTranscript: false }).map((i) => i.id)).toEqual(["m2"]);
    expect(filterEntityMeetings(items, { query: "ana@acme.com", projectFilter: "", withNotes: false, withTranscript: false }).map((i) => i.id)).toEqual(["m3"]);
  });

  it("filters unfiled meetings to last 30 days and excludes self from Often With", () => {
    expect(isUnfiledRecentMeeting(meeting("recent", { date: "2026-11-10T10:00:00Z" }), now)).toBe(true);
    expect(isUnfiledRecentMeeting(meeting("stale", { date: "2026-10-10T10:00:00Z" }), now)).toBe(false);
    expect(isUnfiledRecentMeeting(meeting("filed", { date: "2026-11-25T10:00:00Z", folderIds: ["f1"] }), now)).toBe(false);

    const allPeople: PersonSummary[] = [
      { key: "ana@acme.com", name: "Ana", email: "ana@acme.com", domain: "acme.com", count: 3, lastAt: "2026-11-26T10:00:00Z" },
      { key: "bo@acme.com", name: "Bo", email: "bo@acme.com", domain: "acme.com", count: 2, lastAt: "2026-11-26T10:00:00Z" },
    ];
    const items = [
      meeting("1", { people: [{ name: "Me", email: "me@resonant.com" }, { name: "Ana", email: "ana@acme.com" }, { name: "Bo", email: "bo@acme.com" }] }),
      meeting("2", { people: [{ name: "Ana", email: "ana@acme.com" }, { name: "Bo", email: "bo@acme.com" }] }),
    ];
    const often = findOftenWithPeople("ana@acme.com", items, allPeople, new Set(["me@resonant.com"]));
    expect(often.map((p) => p.key)).toEqual(["bo@acme.com"]);
    expect(often[0]!.count).toBe(2);
  });
});

describe("Sidebar scroll fade flags & domain normalization", () => {
  it("computes top/bottom fade flags at scroll boundaries", () => {
    expect(computeScrollFadeFlags({ scrollTop: 0, scrollHeight: 200, clientHeight: 200 })).toEqual({ moreAbove: false, moreBelow: false });
    expect(computeScrollFadeFlags({ scrollTop: 0, scrollHeight: 320, clientHeight: 200 })).toEqual({ moreAbove: false, moreBelow: true });
    expect(computeScrollFadeFlags({ scrollTop: 24, scrollHeight: 320, clientHeight: 200 })).toEqual({ moreAbove: true, moreBelow: true });
    expect(computeScrollFadeFlags({ scrollTop: 120, scrollHeight: 320, clientHeight: 200 })).toEqual({ moreAbove: true, moreBelow: false });
  });

  it("normalizes company domain inputs and rejects emails or blanks", () => {
    expect(normalizeDomainInput("https://www.LastTool.com/about")).toBe("lasttool.com");
    expect(normalizeDomainInput("@acme.co.uk")).toBe("acme.co.uk");
    expect(normalizeDomainInput("user@acme.com")).toBeNull();
    expect(normalizeDomainInput("localhost")).toBeNull();
    expect(normalizeDomainInput("  ")).toBeNull();
  });
});

describe("Rendered Base UI menus and filtered Unfiled triage", () => {
  it("opens the Projects + template menu and renders menu labels without MenuGroup errors", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(
        createElement(
          "div",
          null,
          createElement(SidebarLibrary, {
            folders: [],
            templates: [{ id: "sales_calls", name: "Sales Calls", hint: "Calls with prospects", suggestedKeywords: ["demo"] }],
            unfiledCount: 0,
            companies: [],
            people: [],
            tags: [],
            scope: { type: "all" },
            setScope: () => undefined,
            onNewFolder: () => undefined,
            onCreateTemplate: () => undefined,
            onRename: () => undefined,
            onRules: () => undefined,
            onDelete: () => undefined,
            collapsedSections: new Set<string>(),
            onToggleSection: () => undefined,
          }),
          createElement(
            Menu.Root,
            { open: true },
            createElement(Menu.Trigger, null, "Spec"),
            createElement(
              Menu.Portal,
              null,
              createElement(
                Menu.Positioner,
                null,
                createElement(
                  Menu.Popup,
                  { className: "menu" },
                  createElement(MenuSpecItems, {
                    entries: [
                      { type: "label", label: "Templates" },
                      { type: "item", label: "Sales Calls" },
                    ],
                  })
                )
              )
            )
          )
        )
      );
    });

    const plusBtn = host.querySelector<HTMLButtonElement>('[aria-label="New project or template"]');
    expect(plusBtn).not.toBeNull();
    await act(async () => {
      plusBtn!.dispatchEvent(new MouseEvent("pointerdown", { bubbles: true, cancelable: true, button: 0 }));
      plusBtn!.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
      plusBtn!.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, button: 0 }));
    });
    expect(document.body.textContent).toContain("Sales Calls");
    expect(document.body.textContent).toContain("Templates");

    await act(async () => {
      root.unmount();
    });
    host.remove();
  });

  it("files the currently highlighted filtered row on y in UnfiledScreen", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);

    const before = await call("home.snapshot");
    const meetingsList = before.items.filter((it) => it.kind === "meeting");
    expect(meetingsList.length).toBeGreaterThanOrEqual(2);
    const first = meetingsList[0]!;
    const second = meetingsList[1]!;

    await act(async () => {
      root.render(
        createElement(UnfiledScreen, {
          meetings: [
            { ...first, title: "Alpha Meeting", folderIds: [], suggestions: [{ kind: "newFolder", folderID: null, name: "AlphaCo", reason: "alpha" }] },
            { ...second, title: "Zeta Pricing Review", folderIds: [], suggestions: [{ kind: "newFolder", folderID: null, name: "ZetaCorp", reason: "zeta" }] },
          ],
          folders: [],
          templates: [],
          selfEmails: new Set<string>(),
          rowMenuSpec: () => ({ entries: [] }),
          onBack: () => undefined,
          onOpenMeeting: () => undefined,
          onNewProjectForItem: () => undefined,
        })
      );
    });

    const input = host.querySelector<HTMLInputElement>('input[type="search"]')!;
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
      setter.call(input, "Zeta");
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "y", bubbles: true }));
      await new Promise((r) => setTimeout(r, 20));
    });

    const after = await call("home.snapshot");
    expect(after.folders?.some((f) => f.name === "ZetaCorp")).toBe(true);
    expect(after.folders?.some((f) => f.name === "AlphaCo")).toBe(false);
    expect(after.items.find((i) => i.id === second.id)?.folderIds?.length).toBe(1);

    await act(async () => {
      root.unmount();
    });
    host.remove();
  });

  it("right-clicking MeetingOrganizePopover tag trigger runs auto-tag without opening row context menu", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);

    let resolvedCount = 0;
    let autoTagCount = 0;
    const m = meeting("m-tag-btn");

    await act(async () => {
      root.render(
        createElement(AppContextMenuHost, {
          resolveMenu: () => {
            resolvedCount += 1;
            return { entries: [{ type: "item" as const, label: "Open Notes" }] };
          },
          children: createElement(
            "div",
            { className: "row", "data-ctx": "item", "data-ctx-id": m.id },
            createElement("span", { className: "row-title" }, "Weekly Sync"),
            createElement(MeetingOrganizePopover, {
              item: m,
              folders: [],
              companies: [],
              allTags: [],
              onOpenScope: () => undefined,
              onNewFolder: () => undefined,
              onChanged: () => undefined,
              trigger: {
                className: "row-act",
                label: "Tags and folders",
                onContextMenu: (e) => {
                  e.preventDefault();
                  e.stopPropagation();
                  autoTagCount += 1;
                },
                children: createElement("span", { className: "tag-icon" }, "#"),
              },
            }),
          ),
        }),
      );
    });

    const triggerIcon = host.querySelector<HTMLElement>(".tag-icon")!;
    expect(triggerIcon).not.toBeNull();
    await act(async () => {
      triggerIcon.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true }));
    });
    expect(autoTagCount).toBe(1);
    expect(resolvedCount).toBe(0);

    // Right-clicking elsewhere on the row still resolves the row context menu.
    const rowTitle = host.querySelector<HTMLElement>(".row-title")!;
    await act(async () => {
      rowTitle.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true }));
    });
    expect(resolvedCount).toBe(1);
    expect(autoTagCount).toBe(1);

    await act(async () => {
      root.unmount();
    });
    host.remove();
  });

  it("blocks free-linking an email already belonging to the open company", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const calls: { method: string; params: unknown }[] = [];
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method.startsWith("org.")) calls.push(msg);
      return msg.method === "icons.domains" ? {} : { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(
          createElement(LinkPersonPopover, {
            company: { id: "co_dom_acme.com", domain: "acme.com", domains: ["acme.com"], name: "Acme", count: 1, people: 1, lastAt: "2026-11-26T10:00:00Z" },
            people: [
              { key: "alice@acme.com", name: "Alice", email: "alice@acme.com", domain: "acme.com", companyId: "co_dom_acme.com", companyName: "Acme", count: 2, lastAt: "2026-11-26T10:00:00Z" },
              { key: "bob@other.com", name: "Bob", email: "bob@other.com", domain: "other.com", companyId: "co_dom_other.com", companyName: "Other", count: 1, lastAt: "2026-11-26T10:00:00Z" },
            ],
            items: [],
            ownDomains: [],
            open: true,
            onOpenChange: () => undefined,
            onLinked: () => undefined,
            trigger: createElement("button", { type: "button" }, "+ Link person"),
          })
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const input = document.body.querySelector<HTMLInputElement>('input[aria-label="Search people or enter email"]')!;
      expect(input).not.toBeNull();
      await act(async () => {
        const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
        setter.call(input, "alice@acme.com");
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(document.body.textContent).toContain("Alice is already linked to Acme.");
      expect(document.body.textContent).not.toContain("Link “alice@acme.com”");
      expect(calls).toEqual([]);
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("atomically moves an explicitly linked person when linking their domain and sends org.undoCompanyLink on Undo", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const undoPayload = {
      targetCompanyId: "co_dom_beta.com",
      addedDomain: "vendor.com",
      previousDomainOwnerId: "co_dom_secret.com",
      email: "alice@vendor.com",
      previousExplicitCompanyId: "co_dom_alpha.com",
      wasExcluded: false,
      createdTargetCompany: false,
      previousTargetHidden: false,
      previousTargetExplicit: true,
    };
    const calls: { method: string; params: unknown }[] = [];
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method.startsWith("org.")) calls.push(msg);
      if (msg.method === "icons.domains") return {};
      if (msg.method === "org.addCompanyDomain") {
        return {
          ok: true,
          changed: true,
          undo: undoPayload,
        };
      }
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    let summary: { label: string; undo?: () => Promise<boolean> } | null = null;
    try {
      await act(async () => {
        root.render(
          createElement(LinkPersonPopover, {
            company: { id: "co_dom_beta.com", domain: "beta.com", domains: ["beta.com"], name: "Beta", count: 1, people: 1, lastAt: "2026-11-26T10:00:00Z" },
            people: [
              {
                key: "alice@vendor.com",
                name: "Alice",
                email: "alice@vendor.com",
                domain: "vendor.com",
                companyId: "co_dom_alpha.com",
                companyName: "Alpha",
                viaLink: true,
                count: 2,
                lastAt: "2026-11-26T10:00:00Z",
              },
            ],
            items: [meeting("m1", { people: [{ name: "Alice", email: "alice@vendor.com" }] })],
            ownDomains: [],
            open: true,
            onOpenChange: () => undefined,
            onLinked: (s) => { summary = s; },
            trigger: createElement("button", { type: "button" }, "+ Link person"),
          })
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const aliceRow = [...document.body.querySelectorAll<HTMLButtonElement>(".pop-list button.mi")]
        .find((b) => b.textContent?.includes("Alice"))!;
      expect(aliceRow).not.toBeUndefined();
      await act(async () => { aliceRow.click(); });

      const domainOption = [...document.body.querySelectorAll<HTMLButtonElement>("form button.mi")]
        .find((b) => b.textContent?.includes("Everyone @vendor.com"))!;
      expect(domainOption).not.toBeUndefined();
      await act(async () => { domainOption.click(); });

      const submitBtn = document.body.querySelector<HTMLButtonElement>('form button[type="submit"]')!;
      await act(async () => { submitBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(calls).toEqual([
        {
          method: "org.addCompanyDomain",
          params: { companyId: "co_dom_beta.com", domain: "vendor.com", email: "alice@vendor.com" },
        },
      ]);
      expect(summary).not.toBeNull();
      expect(summary!.label).toBe("Alice & @vendor.com linked");
      expect(summary!.undo).toBeTypeOf("function");
      await act(async () => { await summary!.undo!(); });

      expect(calls[1]).toEqual({
        method: "org.undoCompanyLink",
        params: undoPayload,
      });
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("uses person-only label and preserves addedDomain: null on Undo when another action already added the domain", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const undoPayload = {
      targetCompanyId: "co_dom_beta.com",
      addedDomain: null,
      previousDomainOwnerId: null,
      email: "alice@vendor.com",
      previousExplicitCompanyId: "co_dom_alpha.com",
      wasExcluded: false,
      createdTargetCompany: false,
      previousTargetHidden: false,
      previousTargetExplicit: true,
    };
    const calls: { method: string; params: unknown }[] = [];
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method.startsWith("org.")) calls.push(msg);
      if (msg.method === "icons.domains") return {};
      if (msg.method === "org.addCompanyDomain") {
        return { ok: true, changed: true, undo: undoPayload };
      }
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    let summary: { label: string; undo?: () => Promise<boolean> } | null = null;
    try {
      await act(async () => {
        root.render(
          createElement(LinkPersonPopover, {
            company: { id: "co_dom_beta.com", domain: "beta.com", domains: ["beta.com"], name: "Beta", count: 1, people: 1, lastAt: "2026-11-26T10:00:00Z" },
            people: [
              {
                key: "alice@vendor.com",
                name: "Alice",
                email: "alice@vendor.com",
                domain: "vendor.com",
                companyId: "co_dom_alpha.com",
                companyName: "Alpha",
                viaLink: true,
                count: 2,
                lastAt: "2026-11-26T10:00:00Z",
              },
            ],
            items: [meeting("m1", { people: [{ name: "Alice", email: "alice@vendor.com" }] })],
            ownDomains: [],
            open: true,
            onOpenChange: () => undefined,
            onLinked: (s) => { summary = s; },
            trigger: createElement("button", { type: "button" }, "+ Link person"),
          })
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const aliceRow = [...document.body.querySelectorAll<HTMLButtonElement>(".pop-list button.mi")]
        .find((b) => b.textContent?.includes("Alice"))!;
      await act(async () => { aliceRow.click(); });
      const domainOption = [...document.body.querySelectorAll<HTMLButtonElement>("form button.mi")]
        .find((b) => b.textContent?.includes("Everyone @vendor.com"))!;
      await act(async () => { domainOption.click(); });
      const submitBtn = document.body.querySelector<HTMLButtonElement>('form button[type="submit"]')!;
      await act(async () => { submitBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(summary!.label).toBe("Alice linked");
      await act(async () => { await summary!.undo!(); });
      expect(calls[1]).toEqual({
        method: "org.undoCompanyLink",
        params: undoPayload,
      });
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("uses org.undoCompanyLink when undoing a free-text corporate person-only link", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const undoPayload = {
      targetCompanyId: "co_dom_beta.com",
      email: "zoe@solo.com",
      previousExplicitCompanyId: null,
      wasExcluded: false,
      createdTargetCompany: false,
      previousTargetHidden: false,
      previousTargetExplicit: true,
    };
    const calls: { method: string; params: unknown }[] = [];
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method.startsWith("org.")) calls.push(msg);
      if (msg.method === "icons.domains") return {};
      if (msg.method === "org.setPersonCompany") {
        return { ok: true, companyId: "co_dom_beta.com", changed: true, undo: undoPayload };
      }
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    let summary: { label: string; undo?: () => Promise<boolean> } | null = null;
    try {
      await act(async () => {
        root.render(
          createElement(LinkPersonPopover, {
            company: { id: "co_dom_beta.com", domain: "beta.com", domains: ["beta.com"], name: "Beta", count: 1, people: 0, lastAt: "2026-11-26T10:00:00Z" },
            people: [],
            items: [],
            ownDomains: [],
            open: true,
            onOpenChange: () => undefined,
            onLinked: (s) => { summary = s; },
            trigger: createElement("button", { type: "button" }, "+ Link person"),
          })
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const input = document.body.querySelector<HTMLInputElement>('input[aria-label="Search people or enter email"]')!;
      await act(async () => {
        const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
        setter.call(input, "zoe@solo.com");
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const linkBtn = [...document.body.querySelectorAll<HTMLButtonElement>(".pop-list button.mi")]
        .find((b) => b.textContent?.includes("zoe@solo.com"))!;
      await act(async () => { linkBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const submitBtn = document.body.querySelector<HTMLButtonElement>('form button[type="submit"]')!;
      await act(async () => { submitBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(calls[0]).toEqual({
        method: "org.setPersonCompany",
        params: { email: "zoe@solo.com", companyId: "co_dom_beta.com", companyName: "Beta" },
      });
      expect(summary!.label).toBe("zoe linked");
      await act(async () => { await summary!.undo!(); });
      expect(calls[1]).toEqual({
        method: "org.undoCompanyLink",
        params: undoPayload,
      });
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("omits Undo when repeating a free-text link of a 0-meeting address absent from people", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const calls: { method: string; params: unknown }[] = [];
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method.startsWith("org.")) calls.push(msg);
      if (msg.method === "icons.domains") return {};
      if (msg.method === "org.setPersonCompany") {
        return { ok: true, companyId: "co_dom_acme.com", changed: false, undo: null };
      }
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    let summary: { label: string; undo?: () => Promise<boolean> } | null = null;
    try {
      await act(async () => {
        root.render(
          createElement(LinkPersonPopover, {
            company: { id: "co_dom_acme.com", domain: "acme.com", domains: ["acme.com"], name: "Acme", count: 1, people: 0, lastAt: "2026-11-26T10:00:00Z" },
            people: [],
            items: [],
            ownDomains: [],
            open: true,
            onOpenChange: () => undefined,
            onLinked: (s) => { summary = s; },
            trigger: createElement("button", { type: "button" }, "+ Link person"),
          })
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const input = document.body.querySelector<HTMLInputElement>('input[aria-label="Search people or enter email"]')!;
      await act(async () => {
        const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
        setter.call(input, "ghost@gmail.com");
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const linkBtn = [...document.body.querySelectorAll<HTMLButtonElement>(".pop-list button.mi")]
        .find((b) => b.textContent?.includes("ghost@gmail.com"))!;
      expect(linkBtn).not.toBeUndefined();
      await act(async () => { linkBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(calls).toEqual([
        {
          method: "org.setPersonCompany",
          params: { email: "ghost@gmail.com", companyId: "co_dom_acme.com", companyName: "Acme" },
        },
      ]);
      expect(summary).toEqual({ label: "ghost@gmail.com is already linked" });
      expect(summary!.undo).toBeUndefined();
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("shows an inline error when CompanyPickerPopover fails to persist a company change", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method === "org.setPersonCompany") {
        throw new Error("Couldn’t save organization state");
      }
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    const onChanged = vi.fn();
    try {
      await act(async () => {
        root.render(
          createElement(CompanyPickerPopover, {
            person: {
              key: "alice@gmail.com",
              name: "Alice",
              email: "alice@gmail.com",
              domain: "gmail.com",
              companyId: "co_dom_alpha.com",
              companyName: "Alpha",
              count: 2,
              lastAt: "2026-11-26T10:00:00Z",
            },
            companies: [
              { id: "co_dom_alpha.com", domain: "alpha.com", domains: ["alpha.com"], name: "Alpha", count: 1, people: 1, lastAt: "2026-11-26T10:00:00Z" },
              { id: "co_dom_beta.com", domain: "beta.com", domains: ["beta.com"], name: "Beta", count: 1, people: 1, lastAt: "2026-11-26T10:00:00Z" },
            ],
            onChanged,
            trigger: createElement("button", { type: "button" }, "Alpha"),
          })
        );
      });

      const triggerBtn = host.querySelector<HTMLButtonElement>("button")!;
      await act(async () => { triggerBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const betaBtn = [...document.body.querySelectorAll<HTMLButtonElement>(".pop-list button.mi")]
        .find((b) => b.textContent?.includes("Beta"))!;
      expect(betaBtn).not.toBeUndefined();
      await act(async () => { betaBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(onChanged).not.toHaveBeenCalled();
      expect(document.body.querySelector(".field-err.pop-err")?.textContent).toBe("Couldn’t save organization state");
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("reports when AddDomainPopover returns changed: false", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method === "org.addCompanyDomain") {
        return { ok: true, changed: false, undo: null };
      }
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    const addedLabels: string[] = [];
    try {
      await act(async () => {
        root.render(
          createElement(AddDomainPopover, {
            company: { id: "co_dom_beta.com", domain: "beta.com", domains: ["beta.com"], name: "Beta", count: 1, people: 1, lastAt: "2026-11-26T10:00:00Z" },
            companies: [
              { id: "co_dom_beta.com", domain: "beta.com", domains: ["beta.com"], name: "Beta", count: 1, people: 1, lastAt: "2026-11-26T10:00:00Z" },
            ],
            items: [],
            open: true,
            onOpenChange: () => undefined,
            onAdded: (label) => { addedLabels.push(label); },
            trigger: createElement("button", { type: "button" }, "+ Add domain"),
          })
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const input = document.body.querySelector<HTMLInputElement>('input[placeholder="lasttool.com"]')!;
      await act(async () => {
        const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
        setter.call(input, "beta.com");
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const submitBtn = document.body.querySelector<HTMLButtonElement>('form button[type="submit"]')!;
      await act(async () => { submitBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(addedLabels).toEqual(["Beta already owns beta.com"]);
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("mockBridge captures previousTargetHidden before unhiding on addCompanyDomain and restores it on Undo", async () => {
    delete window.webkit;
    await call("org.hideEntity", { kind: "company", key: "co_dom_linear.app", hidden: true });
    const hiddenSnap = await call("home.snapshot");
    expect(hiddenSnap.companies?.some((c) => c.id === "co_dom_linear.app")).toBe(false);

    const addRes = await call("org.addCompanyDomain", {
      companyId: "co_dom_linear.app",
      domain: "linear-alias.example",
    });
    expect(addRes.changed).toBe(true);
    expect(addRes.undo?.previousTargetHidden).toBe(true);
    const unhiddenSnap = await call("home.snapshot");
    expect(unhiddenSnap.companies?.some((c) => c.id === "co_dom_linear.app")).toBe(true);

    const undoRes = await call("org.undoCompanyLink", addRes.undo!);
    expect(undoRes.changed).toBe(true);
    const restoredHiddenSnap = await call("home.snapshot");
    expect(restoredHiddenSnap.companies?.some((c) => c.id === "co_dom_linear.app")).toBe(false);
  });

  it("CompanyScreen keeps Undo retryable on save failure, explains superseded changed: false, and clears on success", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    let undoMode: "fail" | "stale" | "ok" = "fail";
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method === "icons.domains" || msg.method === "icons.native") return {};
      if (msg.method === "meetings.today") return { calendarAccess: false, events: [], live: null };
      if (msg.method === "org.setPersonCompany") {
        return {
          ok: true,
          companyId: "co_dom_beta.com",
          changed: true,
          undo: {
            targetCompanyId: "co_dom_beta.com",
            email: "sara@gmail.com",
            previousExplicitCompanyId: null,
            wasExcluded: false,
            createdTargetCompany: false,
            previousTargetHidden: false,
            previousTargetExplicit: true,
            expectedCompanyId: "co_dom_beta.com",
            expectsUnlinked: false,
            expectedRevision: 1,
          },
        };
      }
      if (msg.method === "org.undoCompanyLink") {
        if (undoMode === "fail") throw new Error("Disk full");
        if (undoMode === "stale") return { ok: true, companyId: null, changed: false };
        return { ok: true, companyId: null, changed: true };
      }
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(CompanyScreen, {
              company: {
                id: "co_dom_beta.com",
                domain: "beta.com",
                domains: ["beta.com"],
                name: "Beta",
                count: 1,
                people: 0,
                lastAt: "2026-11-26T10:00:00Z",
                linkSuggestion: { email: "sara@gmail.com", name: "Sara", count: 3, reason: "Met together with Beta" },
              },
              companies: [
                { id: "co_dom_beta.com", domain: "beta.com", domains: ["beta.com"], name: "Beta", count: 1, people: 0, lastAt: "2026-11-26T10:00:00Z" },
              ],
              people: [],
              items: [],
              folders: [],
              selfEmails: new Set<string>(),
              ownDomains: [],
              headerMenu: { entries: [] },
              rowMenuSpec: () => ({ entries: [] }),
              onBack: () => undefined,
              onOpenPerson: () => undefined,
              onOpenMeeting: () => undefined,
            })
          )
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const linkSuggBtn = host.querySelector<HTMLButtonElement>("button.sugg-add")!;
      expect(linkSuggBtn).not.toBeNull();
      await act(async () => { linkSuggBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(host.querySelector(".ent-status")?.textContent).toContain("Sara linked");

      // 1. Persistence error keeps notice and Undo button available for retry.
      undoMode = "fail";
      const undoBtn1 = [...host.querySelectorAll<HTMLButtonElement>(".ent-status button")].find((b) => b.textContent === "Undo")!;
      await act(async () => { undoBtn1.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(host.querySelector(".ent-status")?.textContent).toContain("Disk full");
      const undoRetryBtn = [...host.querySelectorAll<HTMLButtonElement>(".ent-status button")].find((b) => b.textContent === "Undo")!;
      expect(undoRetryBtn).not.toBeUndefined();

      // 2. Retry returning changed: false surfaces superseded explanation and removes Undo button.
      undoMode = "stale";
      await act(async () => { undoRetryBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      expect(host.querySelector(".ent-status")?.textContent).toContain("Couldn’t undo because a newer change superseded it.");
      expect(host.querySelector(".ent-status button")).toBeNull();

      // 3. Successful Undo clears the status notice.
      undoMode = "ok";
      await act(async () => { linkSuggBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      const undoBtnOk = [...host.querySelectorAll<HTMLButtonElement>(".ent-status button")].find((b) => b.textContent === "Undo")!;
      await act(async () => { undoBtnOk.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      expect(host.querySelector(".ent-status")).toBeNull();
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("mockBridge resolves hidden domain owners to null and rejects ABA stale Undo by revision", async () => {
    delete window.webkit;
    await call("org.hideEntity", { kind: "company", key: "co_dom_vercel.com", hidden: true });
    const reLink = await call("org.setPersonCompany", { email: "nik@vercel.com", companyId: "co_dom_vercel.com", companyName: "Vercel" });
    expect(reLink.changed).toBe(true);
    const reLinkUndo = await call("org.undoCompanyLink", reLink.undo!);
    expect(reLinkUndo.changed).toBe(true);
    const snapAfter = await call("home.snapshot");
    expect(snapAfter.companies?.some((c) => c.id === "co_dom_vercel.com")).toBe(false);

    // ABA move via mockBridge: Alpha -> Beta (capture undo1) -> Gamma -> Beta, then old Beta Undo returns changed: false.
    await call("org.setPersonCompany", { email: "aba-mock@gmail.com", companyId: "co_dom_alpha.com", companyName: "Alpha" });
    const toBeta1 = await call("org.setPersonCompany", { email: "aba-mock@gmail.com", companyId: "co_dom_beta.com", companyName: "Beta" });
    await call("org.setPersonCompany", { email: "aba-mock@gmail.com", companyId: "co_dom_gamma.com", companyName: "Gamma" });
    await call("org.setPersonCompany", { email: "aba-mock@gmail.com", companyId: "co_dom_beta.com", companyName: "Beta" });
    const abaRes = await call("org.undoCompanyLink", toBeta1.undo!);
    expect(abaRes.changed).toBe(false);
  });

  it("CompanyScreen renders strictly authoritative visible members and ignores omitted/hidden attendees", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method === "icons.domains" || msg.method === "icons.native") return {};
      if (msg.method === "meetings.today") return { calendarAccess: false, events: [], live: null };
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const acmeMeetings = [
      meeting("m1", {
        companyIds: ["co_dom_acme.com"],
        people: [
          { name: "Visible Person", email: "visible@acme.com" },
          { name: "Hidden Person", email: "hidden@acme.com" },
          { name: "Moved Person", email: "moved@acme.com" },
        ],
      }),
    ];

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(CompanyScreen, {
              company: {
                id: "co_dom_acme.com",
                domain: "acme.com",
                domains: ["acme.com"],
                name: "Acme",
                count: 1,
                people: 1,
                members: [
                  {
                    key: "visible@acme.com",
                    name: "Visible Person",
                    email: "visible@acme.com",
                    domain: "acme.com",
                    viaLink: false,
                    count: 1,
                  },
                ],
                lastAt: "2026-11-26T10:00:00Z",
              },
              companies: [],
              people: [],
              items: acmeMeetings,
              folders: [],
              selfEmails: new Set<string>(),
              ownDomains: [],
              headerMenu: { entries: [] },
              rowMenuSpec: () => ({ entries: [] }),
              onBack: () => undefined,
              onOpenPerson: () => undefined,
              onOpenMeeting: () => undefined,
            })
          )
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const listText = host.querySelector("ul.co-people")?.textContent ?? "";
      expect(listText).toContain("Visible Person");
      expect(listText).not.toContain("Hidden Person");
      expect(listText).not.toContain("Moved Person");

      // Legacy fixture with omitted company.members and empty people must never scan meeting attendees.
      await act(async () => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(CompanyScreen, {
              company: {
                id: "co_dom_acme.com",
                domain: "acme.com",
                domains: ["acme.com"],
                name: "Acme",
                count: 1,
                people: 0,
                lastAt: "2026-11-26T10:00:00Z",
              },
              companies: [],
              people: [],
              items: acmeMeetings,
              folders: [],
              selfEmails: new Set<string>(),
              ownDomains: [],
              headerMenu: { entries: [] },
              rowMenuSpec: () => ({ entries: [] }),
              onBack: () => undefined,
              onOpenPerson: () => undefined,
              onOpenMeeting: () => undefined,
            })
          )
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      expect(host.querySelector("ul.co-people")).toBeNull();
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("navigating directly from company A to company B clears pending Undo notice and App keys CompanyScreen by ID", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const appSource = readFileSync(
      join(resolve(dirname(fileURLToPath(import.meta.url)), ".."), "App.tsx"),
      "utf8"
    );
    expect(appSource).toContain("key={scopeCompany.id || `co_dom_${scopeCompany.domain}`}");

    const postMessage = vi.fn(async (msg: { method: string; params: unknown }) => {
      if (msg.method === "icons.domains" || msg.method === "icons.native") return {};
      if (msg.method === "meetings.today") return { calendarAccess: false, events: [], live: null };
      if (msg.method === "org.setPersonCompany") {
        return {
          ok: true,
          companyId: "co_dom_alpha-nav.example",
          changed: true,
          undo: {
            targetCompanyId: "co_dom_alpha-nav.example",
            email: "sara@gmail.com",
            previousExplicitCompanyId: null,
            wasExcluded: false,
            createdTargetCompany: false,
            previousTargetHidden: false,
            previousTargetExplicit: true,
            expectedCompanyId: "co_dom_alpha-nav.example",
            expectsUnlinked: false,
            expectedRevision: 1,
          },
        };
      }
      return { ok: true };
    });
    window.webkit = {
      messageHandlers: { resonant: { postMessage } },
    } as unknown as typeof window.webkit;

    const alpha = {
      id: "co_dom_alpha-nav.example",
      domain: "alpha-nav.example",
      domains: ["alpha-nav.example"],
      name: "Alpha Nav",
      count: 1,
      people: 0,
      lastAt: "2026-11-26T10:00:00Z",
      linkSuggestion: { email: "sara@gmail.com", name: "Sara", count: 3, reason: "Met together with Alpha Nav" },
    };
    const beta = {
      id: "co_dom_beta-nav.example",
      domain: "beta-nav.example",
      domains: ["beta-nav.example"],
      name: "Beta Nav",
      count: 1,
      people: 0,
      lastAt: "2026-11-26T10:00:00Z",
    };

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(CompanyScreen, {
              key: alpha.id,
              company: alpha,
              companies: [alpha, beta],
              people: [],
              items: [],
              folders: [],
              selfEmails: new Set<string>(),
              ownDomains: [],
              headerMenu: { entries: [] },
              rowMenuSpec: () => ({ entries: [] }),
              onBack: () => undefined,
              onOpenPerson: () => undefined,
              onOpenMeeting: () => undefined,
            })
          )
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      const linkBtn = host.querySelector<HTMLButtonElement>("button.sugg-add")!;
      await act(async () => { linkBtn.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      expect(host.querySelector(".ent-status")?.textContent).toContain("Sara linked");

      await act(async () => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(CompanyScreen, {
              key: beta.id,
              company: beta,
              companies: [alpha, beta],
              people: [],
              items: [],
              folders: [],
              selfEmails: new Set<string>(),
              ownDomains: [],
              headerMenu: { entries: [] },
              rowMenuSpec: () => ({ entries: [] }),
              onBack: () => undefined,
              onOpenPerson: () => undefined,
              onOpenMeeting: () => undefined,
            })
          )
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      expect(host.querySelector(".ent-status")).toBeNull();
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
      delete window.webkit;
    }
  });

  it("mockBridge preserves hidden company primary domain index on Undo and ignores no-op rule/visibility writes for revision", async () => {
    delete window.webkit;
    await call("org.addCompanyDomain", { companyId: "co_dom_first-ord.example", domain: "second-ord.example" });
    await call("org.hideEntity", { kind: "company", key: "co_dom_first-ord.example", hidden: true });

    const moveRes = await call("org.addCompanyDomain", {
      companyId: "co_dom_target-ord.example",
      domain: "first-ord.example",
    });
    expect(moveRes.changed).toBe(true);
    expect(moveRes.undo?.previousDomainOwnerIndex).toBe(0);

    const undoRes = await call("org.undoCompanyLink", moveRes.undo!);
    expect(undoRes.changed).toBe(true);

    await call("org.hideEntity", { kind: "company", key: "co_dom_first-ord.example", hidden: false });
    const snap = await call("home.snapshot");
    const restored = snap.companies?.find((c) => c.id === "co_dom_first-ord.example");
    expect(restored?.domain).toBe("first-ord.example");
    expect(restored?.domains).toEqual(["first-ord.example", "second-ord.example"]);

    await call("org.hideEntity", { kind: "company", key: "co_dom_noopvis.example", hidden: true });
    const linkRes = await call("org.setPersonCompany", {
      email: "noop-rev@gmail.com",
      companyId: "co_dom_target-ord.example",
      companyName: "Target Ord",
    });
    expect(linkRes.changed).toBe(true);

    await call("org.removeRule", { ruleId: "nonexistent-rule-id" });
    await call("org.hideEntity", { kind: "company", key: "co_dom_noopvis.example", hidden: true });

    const undoAfterNoOps = await call("org.undoCompanyLink", linkRes.undo!);
    expect(undoAfterNoOps.changed).toBe(true);

    // Changing Alpha's entity filing rule folder updates it in place (preserving rule ID and Alpha-over-Beta order).
    await call("org.setEntityRule", { kind: "company", value: "co_dom_alpha-prec.example", folderId: "f-prec-a1" });
    await call("org.setEntityRule", { kind: "company", value: "co_dom_beta-prec.example", folderId: "f-prec-b1" });
    const snapBeforeMove = await call("home.snapshot");
    const alphaRuleBefore = snapBeforeMove.rules?.find((r) => r.value === "co_dom_alpha-prec.example");
    expect(alphaRuleBefore?.id).toBeTruthy();

    await call("org.setEntityRule", { kind: "company", value: "co_dom_alpha-prec.example", folderId: "f-prec-a2" });
    const snapAfterMove = await call("home.snapshot");
    const precRules = (snapAfterMove.rules ?? []).filter(
      (r) => r.value === "co_dom_alpha-prec.example" || r.value === "co_dom_beta-prec.example"
    );
    expect(precRules.map((r) => r.value)).toEqual(["co_dom_alpha-prec.example", "co_dom_beta-prec.example"]);
    expect(precRules[0]?.id).toBe(alphaRuleBefore?.id);
    expect(precRules[0]?.folderId).toBe("f-prec-a2");
  });
});

describe("filterEntityMeetings company filter and ProjectScreen", () => {
  it("filters meetings by companyFilter, __no_company, and company query match", () => {
    const seq: CompanySummary = { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 1, people: 1, lastAt: "2026-12-01T10:00:00Z" };
    const acme: CompanySummary = { id: "co_dom_acme.com", domain: "acme.com", name: "Acme", count: 1, people: 1, lastAt: "2026-12-01T10:00:00Z" };
    const mSeq = meeting("m-seq", { title: "Partner Sync", companyIds: ["co_dom_sequoia.com"] });
    const mAcme = meeting("m-acme", { title: "Vendor Chat", companyIds: ["co_dom_acme.com"] });
    const mNone = meeting("m-none", { title: "Internal Direct", companyIds: [] });
    const companiesForItem = (it: FeedItem) =>
      (it.companyIds ?? []).flatMap((id) => (id === seq.id ? [seq] : id === acme.id ? [acme] : []));

    expect(
      filterEntityMeetings([mSeq, mAcme, mNone], {
        query: "",
        projectFilter: "",
        withNotes: false,
        withTranscript: false,
        companyFilter: "co_dom_sequoia.com",
        companiesForItem,
      }).map((m) => m.id)
    ).toEqual(["m-seq"]);

    expect(
      filterEntityMeetings([mSeq, mAcme, mNone], {
        query: "",
        projectFilter: "",
        withNotes: false,
        withTranscript: false,
        companyFilter: "__no_company",
        companiesForItem,
      }).map((m) => m.id)
    ).toEqual(["m-none"]);

    expect(
      filterEntityMeetings([mSeq, mAcme, mNone], {
        query: "acme.com",
        projectFilter: "",
        withNotes: false,
        withTranscript: false,
        companiesForItem,
      }).map((m) => m.id)
    ).toEqual(["m-acme"]);
  });

  it("renders ProjectScreen meetings-only timeline with company labels, +N overflow, and company filter", async () => {
    const folder: FolderSummary = { id: "f-vc", name: "VC", count: 3, builtIn: false, origin: "custom", lastAt: "2026-12-01T10:00:00Z" };
    const seq: CompanySummary = { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 2, people: 1, lastAt: "2026-12-01T10:00:00Z" };
    const bench: CompanySummary = { id: "co_dom_benchmark.com", domain: "benchmark.com", name: "Benchmark", count: 1, people: 1, lastAt: "2026-11-30T10:00:00Z" };
    const idx: CompanySummary = { id: "co_dom_index.com", domain: "index.com", name: "Index", count: 1, people: 1, lastAt: "2026-11-29T10:00:00Z" };
    const rules: FilingRuleDTO[] = [
      { id: "r1", folderId: "f-vc", kind: "company", value: "co_dom_sequoia.com" },
      { id: "r2", folderId: "f-vc", kind: "company", value: "co_dom_benchmark.com" },
    ];
    const items: FeedItem[] = [
      meeting("d-1", { kind: "dictation", folderIds: ["f-vc"], title: "Should be excluded" }),
      meeting("m-multi", {
        title: "Joint Syndicate Sync",
        date: "2026-12-01T10:00:00Z",
        companyIds: ["co_dom_sequoia.com", "co_dom_benchmark.com", "co_dom_index.com"],
      }),
      meeting("m-hist", {
        title: "Historical Sequoia Pitch",
        date: "2026-11-20T10:00:00Z",
        folderIds: [],
        companyIds: ["co_dom_sequoia.com"],
      }),
    ];

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(ProjectScreen, {
              folder,
              folders: [folder],
              rules,
              companies: [seq, bench, idx],
              items,
              selfEmails: new Set<string>(),
              headerMenu: { entries: [] },
              rowMenuSpec: () => ({ entries: [] }),
              onBack: () => undefined,
              onOpenMeeting: () => undefined,
              onOpenRules: () => undefined,
            })
          )
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

      expect(host.querySelector(".ent-title")?.textContent).toBe("VC");
      expect(host.querySelectorAll(".tabs-bar")).toHaveLength(0);
      expect(host.querySelectorAll("button button")).toHaveLength(0);
      const titles = [...host.querySelectorAll(".mrow .ttl")].map((el) => el.textContent);
      expect(titles).toEqual(["Joint Syndicate Sync", "Historical Sequoia Pitch"]);

      const multiRow = [...host.querySelectorAll(".mrow")].find((r) => r.textContent?.includes("Joint Syndicate Sync"))!;
      expect(multiRow.querySelector(".mrow-co")?.textContent).toBe("Sequoia +2");
      expect(multiRow.querySelector(".mrow-co")?.getAttribute("title")).toBe("Sequoia, Benchmark, Index");
      expect(host.querySelectorAll(".mrow .co-chip, .mrow .k")).toHaveLength(0);

      // Open Company filter menu and filter to Benchmark
      const filterTrigger = [...host.querySelectorAll(".ent-tools button")].find((b) => b.textContent === "All companies") as HTMLButtonElement;
      await act(async () => { filterTrigger.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      const benchOption = [...document.querySelectorAll('[role="menuitemradio"]')].find((el) =>
        el.textContent?.includes("Benchmark")
      ) as HTMLElement;
      expect(benchOption).toBeTruthy();
      await act(async () => { benchOption.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      expect([...host.querySelectorAll(".mrow .ttl")].map((el) => el.textContent)).toEqual(["Joint Syndicate Sync"]);

      // The filter already names the company: rows drop it, the toolbar shows how much is hidden
      expect(host.querySelector(".mrow-co")).toBeNull();
      expect(host.querySelector(".ent-filtered [role='status']")?.textContent).toBe("1 of 2");
      const clear = host.querySelector<HTMLButtonElement>(".ent-filtered button")!;
      expect(clear.textContent).toBe("Clear");
      await act(async () => { clear.click(); });
      expect(host.querySelectorAll(".mrow")).toHaveLength(2);
      expect(host.querySelector(".ent-filtered button")).toBeNull();
      expect(host.querySelector(".mrow-co")).not.toBeNull();
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
    }
  });

  const vc: FolderSummary = { id: "f-vc", name: "VC", count: 1, builtIn: false, origin: "custom", lastAt: "2026-11-26T10:00:00Z" };
  const co = (name: string, domain: string): CompanySummary => ({
    id: `co_dom_${domain}`, domain, name, count: 1, people: 1, lastAt: "2026-11-26T10:00:00Z",
  });
  const companyRule = (c: CompanySummary): FilingRuleDTO => ({ id: `r-${c.domain}`, folderId: "f-vc", kind: "company", value: c.id! });

  const menu: MenuSpec = { entries: [{ type: "item", label: "Open", onSelect: () => undefined }] };

  async function renderProject(
    over: Partial<Parameters<typeof ProjectScreen>[0]>,
    check: (host: HTMLElement) => Promise<void> | void
  ) {
    const host = document.createElement("div");
    document.body.append(host);
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(
          createElement(
            MeetingsProvider,
            null,
            createElement(ProjectScreen, {
              folder: vc,
              folders: [vc],
              rules: [],
              companies: [],
              items: [],
              selfEmails: new Set<string>(),
              headerMenu: menu,
              rowMenuSpec: () => menu,
              onBack: () => undefined,
              onOpenMeeting: () => undefined,
              onOpenRules: () => undefined,
              ...over,
            })
          )
        );
      });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      await check(host);
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
    }
  }

  it("keeps the project header to one line of facts with a link to the filing rules", async () => {
    const cos = [co("Sequoia", "sequoia.com"), co("Accel", "accel.com"), co("Index", "index.com")];
    const onOpenRules = vi.fn();
    const items = [meeting("today", { date: new Date().toISOString(), folderIds: ["f-vc"] })];
    await renderProject({ companies: cos, rules: cos.map(companyRule), items, onOpenRules }, async (host) => {
      expect(host.querySelector('[aria-label^="Ask about"]')).toBeNull();
      expect(host.querySelectorAll(".md-acts button")).toHaveLength(1);
      expect(host.querySelector(".ent-stats, .proj-companies, .ent-bar h2")).toBeNull();
      expect(host.querySelector(".proj-meta")?.textContent).toBe("1 meeting·last met today·auto-files Sequoia, Accel +1");
      await act(async () => { host.querySelector<HTMLButtonElement>(".proj-rules-link")!.click(); });
      expect(onOpenRules).toHaveBeenCalledOnce();
    });
  });

  it("falls back to a rule count, then to a quiet Filing rules action", async () => {
    const keyword: FilingRuleDTO = { id: "r-kw", folderId: "f-vc", kind: "titleContains", value: "fundraise" };
    const elsewhere: FilingRuleDTO = { id: "r-x", folderId: "f-other", kind: "titleContains", value: "hiring" };
    await renderProject({ rules: [keyword, elsewhere] }, (host) => {
      expect(host.querySelector(".proj-meta")?.textContent).toBe("0 meetings·1 filing rule");
    });
    const onOpenRules = vi.fn();
    await renderProject({ rules: [elsewhere], onOpenRules }, async (host) => {
      expect(host.querySelector(".proj-rules-link")).toBeNull();
      const action = host.querySelector<HTMLButtonElement>(".proj-meta .ent-acts")!;
      expect(action.textContent).toBe("Filing rules");
      await act(async () => { action.click(); });
      expect(onOpenRules).toHaveBeenCalledOnce();
    });
  });

  it("leaves the user's own company off rows and out of the company filter", async () => {
    const own = co("Sourcetms", "sourcetms.com");
    const partlyOwn: CompanySummary = { ...co("Joint Venture", "jv.com"), domains: ["jv.com", "sourcetms.com"] };
    const cos = [own, partlyOwn, co("Sequoia", "sequoia.com")];
    const items = [
      meeting("ext", { folderIds: ["f-vc"], companyIds: cos.map((c) => c.id!) }),
      meeting("int", { folderIds: ["f-vc"], companyIds: [own.id!] }),
    ];
    await renderProject({ companies: cos, items, ownDomains: [" SourceTMS.com "] }, async (host) => {
      expect([...host.querySelectorAll(".mrow-co")].map((el) => el.textContent)).toEqual(["Joint Venture +1"]);
      const trigger = [...host.querySelectorAll<HTMLButtonElement>(".ent-tools button")].find((b) => b.textContent === "All companies")!;
      await act(async () => { trigger.click(); });
      await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
      const options = [...document.querySelectorAll('[role="menuitemradio"]')].map((el) => el.textContent);
      expect(options).toEqual(["All companies2", "Joint Venture1", "Sequoia1", "No company1"]);
    });
  });

  it("renders compact rows without a gist and moves faces into the hover rail", async () => {
    const items = [
      meeting("noise", { title: "Pitch", folderIds: ["f-vc"], notesPreview: "Pitch with Speaker 1, Them (20m) focused on pricing, work.", hasNotes: true, hasTranscript: true, people: [{ name: "Ana", email: "ana@acme.com" }] }),
      meeting("bare", { title: "Intro", folderIds: ["f-vc"], notesPreview: null, hasNotes: false, hasTranscript: true }),
      meeting("real", { title: "Terms", folderIds: ["f-vc"], notesPreview: "Agreed on a pilot.", hasNotes: true, hasTranscript: true }),
    ];
    await renderProject({ items }, (host) => {
      const row = (title: string) => [...host.querySelectorAll<HTMLElement>(".mrow")].find((el) => el.querySelector(".ttl")?.textContent === title)!;
      expect(row("Pitch").querySelector(".sub")).toBeNull();
      expect(row("Pitch").classList.contains("has-sub")).toBe(false);
      expect(row("Intro").querySelector(".sub.muted")?.textContent).toBe("Transcript only");
      expect(row("Terms").querySelector(".sub")?.textContent).toBe("Agreed on a pilot.");
      expect(row("Terms").classList.contains("has-sub")).toBe(true);
      expect(row("Pitch").querySelector(".row-acts .faces-sm")).not.toBeNull();
      expect(host.querySelector(".row-right .faces-sm")).toBeNull();
      expect([...row("Pitch").querySelectorAll(".row-acts button")].map((b) => b.getAttribute("aria-label"))).toEqual(["Open Transcript", "Organize"]);
      expect(row("Pitch").querySelector(".mrow-date-m")?.textContent).toBe(row("Pitch").querySelector(".t")?.textContent);
      const header = host.querySelector(".group-h")!;
      expect(header.className).toBe("group-h");
      expect(header.textContent).toMatch(/^November( 2026)?$/);
    });
  });

  it("PersonScreen has no Ask button but keeps its stats", async () => {
    const host = document.createElement("div");
    document.body.append(host);
    const root = createRoot(host);
    const ana: PersonSummary = { key: "ana@acme.com", name: "Ana", email: "ana@acme.com", domain: "acme.com", count: 1, lastAt: "2026-11-26T10:00:00Z" };
    try {
      await act(async () => {
        root.render(
          createElement(MeetingsProvider, null, createElement(PersonScreen, {
            person: ana,
            allPeople: [ana],
            companies: [],
            items: [meeting("1", { people: [{ name: "Ana", email: "ana@acme.com" }] })],
            folders: [],
            selfEmails: new Set<string>(),
            headerMenu: { entries: [] },
            rowMenuSpec: () => ({ entries: [] }),
            onBack: () => undefined,
            onOpenPerson: () => undefined,
            onOpenCompany: () => undefined,
            onOpenMeeting: () => undefined,
          }))
        );
      });
      expect(host.querySelector('[aria-label^="Ask about"]')).toBeNull();
      expect(host.querySelector(".ent-stats")).not.toBeNull();
      expect(host.querySelector(".ent-bar h2")?.textContent).toBe("Meetings 1");
      expect([...host.querySelectorAll(".ent-tools button")].map((b) => b.textContent)).toContain("All projects");
    } finally {
      await act(async () => { root.unmount(); });
      host.remove();
    }
  });
});

describe("meeting row gist", () => {
  it.each([
    ["Pitch (20m) focused on hiring.", "Sync"],
    ["Pitch (20m).", "Pitch"],
    ["Discussion focused on hiring.", "Sync"],
    ["Meeting notes captured.", "Sync"],
    ["No notes or speech captured yet.", "Sync"],
    ["No notes yet", "Sync"],
    ["Recording only", "Sync"],
    ["**Sync** with Speaker 2", "Other"],
    ["Sync with Speaker 1, Them, Thomas (34m)", "Other"],
    ["Sync with Them (12m)", "Other"],
    ["Call with ana@acme.com (32m)", "Other"],
    ["**Acme Sync** with Ana and Bo", "Acme Sync"],
    ["Sync with Alice, Bob focused on work, company.", "Sync"],
    ["acme sync", "Acme Sync"],
    ["## Context & Introductions", "Sync"],
    ["**Next Steps:**", "Sync"],
    ["  ", "Sync"],
  ])("treats %j as noise", (text, title) => {
    expect(isSyntheticSummaryNoise(text, title)).toBe(true);
  });

  it.each([
    ["Agreed to pilot SSO with Acme's onboarding cohort.", "Acme Sync"],
    ["The team focused on churn.", "Sync"],
    ["Agreed to share pricing with them.", "Sync"],
    ["Discussion focused on reducing onboarding friction. We agreed to launch Friday.", "Sync"],
    ["Meeting with Acme confirmed the renewal.", "Meeting"],
    ["Meeting with Acme confirmed renewal. We focused on onboarding.", "Meeting"],
    ["**Meeting** with Acme confirmed the renewal.", "Meeting"],
    ["Meeting with Acme focused on onboarding.", "Meeting"],
    ["Summary of open pricing questions for NewCo.", "Sync"],
    ["Budget approved.", ""],
  ])("keeps %j", (text, title) => {
    expect(isSyntheticSummaryNoise(text, title)).toBe(false);
  });

  it("returns the gist, Transcript only, legacy text, or nothing", () => {
    expect(previewLine(meeting("1", { notesPreview: " Agreed on a pilot. ", hasNotes: true }))).toEqual({ text: "Agreed on a pilot.", muted: false });
    expect(previewLine(meeting("2", { notesPreview: null, hasNotes: false, hasTranscript: true }))).toEqual({ text: "Transcript only", muted: true });
    expect(previewLine(meeting("3", { notesPreview: "Overview", hasNotes: true, hasTranscript: true }))).toBeNull();
    expect(previewLine(meeting("4", { notesPreview: null, hasNotes: false, hasTranscript: false, text: "Raw text" }))).toBeNull();
    expect(previewLine(meeting("5", { text: "Quarterly review" }))).toEqual({ text: "Quarterly review", muted: false });
    expect(previewLine(meeting("6", { text: "Meeting 6" }))).toBeNull();
  });
});
