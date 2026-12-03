import { createElement } from "react";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MeetingOrganizePopover, SidebarLibrary, TagDialog } from "../components/Organize";
import { currentTagMutationGen, reconcileSnapshotTags, resetTagQueue } from "../organization";
import { installTips } from "../tips";
import type { CompanySummary, FeedItem, FolderSummary } from "../bridge";

// The meeting Organize popover, rendered for real: its trigger keeps a name
// that isn't the ⋯ menu's ("Organize"), and it opens on the automatic company
// folder, the folder list and the tags, writing through org.* as you click.

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const meeting: FeedItem = {
  id: "m1", kind: "meeting", title: "Investor update — Q4", text: "Board pitch prep.", date: "2026-11-26T10:00:00Z",
  appName: "Zoom", bundleId: null, url: null, durationSeconds: 1800, wordCount: 3000,
  people: [{ name: "Nik", email: "nik@speedinvest.com" }, { name: "Me", email: "me@supercenter.app" }],
  folderIds: [], tags: ["onboarding"],
  suggestions: [{ kind: "folder", folderID: "customers", name: "Customers", reason: "1 meeting with speedinvest.com is here" }],
};
const folders: FolderSummary[] = [{ id: "customers", name: "Customers", count: 1, builtIn: true }, { id: "f-x", name: "Hiring", count: 0 }];
const companies: CompanySummary[] = [{ domain: "speedinvest.com", name: "Speedinvest", count: 2, people: 1, lastAt: "2026-11-26T10:00:00Z" }];

let root: Root;
let host: HTMLDivElement;
let calls: { method: string; params: unknown }[];

beforeEach(() => {
  calls = [];
  window.webkit = {
    messageHandlers: {
      resonant: {
        postMessage: vi.fn(async (m: { method: string; params: unknown }) => {
          calls.push(m);
          return m.method === "org.autoTag" ? { ok: true, tags: ["onboarding", "investor"] } : { ok: true };
        }),
      },
    },
  } as unknown as typeof window.webkit;
  host = document.createElement("div");
  document.body.appendChild(host);
  root = createRoot(host);
});

afterEach(() => {
  act(() => root.unmount());
  host.remove();
  delete window.webkit;
  resetTagQueue();
});

const flush = () => act(async () => { await new Promise((r) => setTimeout(r, 0)); });

async function render(onOpenScope = vi.fn(), onNewFolder = vi.fn(), onChanged = vi.fn()) {
  await act(async () => {
    root.render(createElement(MeetingOrganizePopover, {
      item: meeting, folders, companies, allTags: [{ name: "hiring", count: 2 }, { name: "q4", count: 1 }],
      onOpenScope, onNewFolder, onChanged,
      trigger: { className: "row-act", label: "Tags and folders", tip: "Auto folder: Speedinvest · Click to organize · Right-click to auto-tag", children: "#" },
    }));
  });
  const trigger = host.querySelector<HTMLButtonElement>("button.row-act")!;
  return { trigger, onOpenScope, onNewFolder, onChanged };
}

async function open(trigger: HTMLButtonElement) {
  await act(async () => { trigger.click(); });
  await flush();
  return document.querySelector<HTMLElement>(".org-pop")!;
}

describe("MeetingOrganizePopover", () => {
  it("has its own accessible name and an instant tooltip, not the ⋯ menu's", async () => {
    const { trigger } = await render();
    expect(trigger.getAttribute("aria-label")).toBe("Tags and folders");
    expect(trigger.dataset.tip).toContain("Auto folder: Speedinvest");
    expect(document.querySelector('[aria-label="Organize"]')).toBeNull();
  });

  it("opens on the automatic folder, folders (suggested one marked) and tag suggestions", async () => {
    const { trigger } = await render();
    const pop = await open(trigger);
    expect(pop).not.toBeNull();
    expect([...pop.querySelectorAll(".org-h")].map((h) => h.textContent)).toEqual(["Automatic folder", "Folder", "Tags"]);
    expect(pop.querySelector(".org-sec .org-pill")?.textContent).toContain("Speedinvest");
    const sugg = pop.querySelector<HTMLElement>(".org-pill.sugg");
    expect(sugg?.textContent).toContain("Customers");
    expect(sugg?.getAttribute("title")).toBe("1 meeting with speedinvest.com is here");
    expect([...pop.querySelectorAll(".org-add")].map((b) => b.textContent)).toEqual(["#roadmap", "#investor"]);
    // Not the ⋯ menu's classes, so menu queries never see it.
    expect(pop.querySelector(".mi")).toBeNull();
  });

  it("files, tags and auto-tags through org.* and reports what auto-tag added", async () => {
    const { trigger, onChanged } = await render();
    const pop = await open(trigger);

    await act(async () => { pop.querySelector<HTMLButtonElement>(".org-pill.sugg")!.click(); });
    expect(calls.at(-1)).toEqual({ method: "org.addToFolder", params: { itemId: "m1", folderId: "customers" } });

    await act(async () => { pop.querySelector<HTMLButtonElement>(".org-add")!.click(); });
    expect(calls.at(-1)).toEqual({ method: "org.setTags", params: { itemId: "m1", tags: ["onboarding", "roadmap"] } });

    await act(async () => { pop.querySelector<HTMLButtonElement>(".org-auto")!.click(); });
    await flush();
    expect(calls.at(-1)).toEqual({ method: "org.autoTag", params: { itemId: "m1" } });
    expect(pop.querySelector(".org-status")?.textContent).toBe("Added #investor");
    expect(onChanged).toHaveBeenCalled();
  });

  it("opens a company and hands New folder… to the dialog, closing itself", async () => {
    const { trigger, onOpenScope, onNewFolder } = await render();
    let pop = await open(trigger);
    await act(async () => { pop.querySelector<HTMLButtonElement>(".org-pill")!.click(); });
    expect(onOpenScope).toHaveBeenCalledWith({ type: "company", domain: "speedinvest.com" });

    pop = await open(trigger);
    const nf = [...pop.querySelectorAll<HTMLButtonElement>(".org-pill.ghost")].find((b) => b.textContent?.includes("New folder"))!;
    await act(async () => { nf.click(); });
    expect(onNewFolder).toHaveBeenCalledWith(meeting);
  });

  it("serializes rapid suggested-tag clicks when the first org.setTags response is delayed", async () => {
    let releaseFirst!: () => void;
    let setCalls = 0;
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (m: { method: string; params: unknown }) => {
            calls.push(m);
            if (m.method === "org.setTags" && ++setCalls === 1) {
              await new Promise<void>((r) => { releaseFirst = r; });
            }
            return { ok: true };
          }),
        },
      },
    } as unknown as typeof window.webkit;

    const { trigger } = await render();
    const pop = await open(trigger);
    const [first, second] = [...pop.querySelectorAll<HTMLButtonElement>(".org-add")];

    await act(async () => { first!.click(); });
    await act(async () => { second!.click(); });
    releaseFirst();
    await flush();
    await flush();

    const setWrites = calls.filter((c) => c.method === "org.setTags").map((c) => (c.params as { tags: string[] }).tags);
    expect(setWrites).toEqual([
      ["onboarding", "roadmap"],
      ["onboarding", "roadmap", "investor"],
    ]);
  });

  it("rejects tags over 40 characters without creating a stale chip", async () => {
    const { trigger } = await render();
    const pop = await open(trigger);
    const input = pop.querySelector<HTMLInputElement>("input[aria-label='Add a tag']")!;
    const setValue = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;

    await act(async () => {
      setValue.call(input, "a".repeat(41));
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => {
      input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });

    expect(calls.filter((c) => c.method === "org.setTags")).toEqual([]);
    expect(pop.querySelector(".org-status.err")?.textContent).toBe("Tags can be at most 40 characters.");
    expect(input.value).toBe("a".repeat(41));
  });

  it("reports 'No new tags found.' when auto-tag runs again with no new tags", async () => {
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (m: { method: string; params: unknown }) => {
            calls.push(m);
            return m.method === "org.autoTag" ? { ok: true, tags: ["onboarding"] } : { ok: true };
          }),
        },
      },
    } as unknown as typeof window.webkit;

    const { trigger } = await render();
    const pop = await open(trigger);
    await act(async () => { pop.querySelector<HTMLButtonElement>(".org-auto")!.click(); });
    await flush();
    expect(pop.querySelector(".org-status")?.textContent).toBe("No new tags found.");
  });

  it("renders all ungrouped companies in the scrollable sidebar section", async () => {
    const tenCompanies: CompanySummary[] = Array.from({ length: 10 }, (_, i) => ({
      domain: `co${i + 1}.com`, name: `Co${i + 1}`, count: 10 - i, people: 1, lastAt: "2026-11-26T10:00:00Z",
    }));
    await act(async () => {
      root.render(createElement(SidebarLibrary, {
        folders, companies: tenCompanies, people: [], tags: [],
        scope: { type: "all" }, setScope: vi.fn(), onNewFolder: vi.fn(), onRename: vi.fn(), onDelete: vi.fn(),
      }));
    });
    const navs = [...host.querySelectorAll("nav.nav")];
    const companyNav = navs[1]!;
    expect(companyNav.classList.contains("nav-sec-body")).toBe(true);
    expect(companyNav.querySelectorAll("button").length).toBe(10);
  });

  it("re-shows the instant tooltip when data-tip-seq increments after pointerdown with identical text", async () => {
    installTips();
    const btn = document.createElement("button");
    btn.dataset.tip = "No new tags found · Auto folder: Speedinvest";
    btn.dataset.tipSeq = "1";
    host.appendChild(btn);

    btn.dispatchEvent(new MouseEvent("pointerover", { bubbles: true, clientX: 20, clientY: 20 }));
    const tip = document.querySelector<HTMLElement>(".tip-float")!;
    expect(tip.hidden).toBe(false);

    btn.dispatchEvent(new MouseEvent("pointerdown", { bubbles: true, button: 2 }));
    expect(tip.hidden).toBe(true);

    btn.dataset.tipSeq = "2";
    await flush();
    expect(tip.hidden).toBe(false);
    expect(tip.textContent).toBe("No new tags found · Auto folder: Speedinvest");
  });

  it("preserves a popover addition when TagDialog saves after the write and snapshot refresh finish", async () => {
    let releasePopoverWrite!: () => void;
    let setCount = 0;
    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (m: { method: string; params: unknown }) => {
            calls.push(m);
            if (m.method === "org.setTags" && ++setCount === 1) {
              await new Promise<void>((r) => { releasePopoverWrite = r; });
            }
            return { ok: true };
          }),
        },
      },
    } as unknown as typeof window.webkit;

    const onChanged = vi.fn();
    const onOpenChange = vi.fn();
    const renderBoth = async (currentItem: FeedItem, dialogOpen: boolean) => {
      await act(async () => {
        root.render(createElement("div", null,
          createElement(MeetingOrganizePopover, {
            item: currentItem, folders, companies, allTags: [{ name: "hiring", count: 2 }],
            onOpenScope: vi.fn(), onNewFolder: vi.fn(), onChanged,
            trigger: { className: "row-act", label: "Tags and folders", children: "#" },
          }),
          createElement(TagDialog, {
            item: dialogOpen ? currentItem : null,
            allTags: [{ name: "hiring", count: 2 }],
            onChanged,
            onOpenChange,
          }),
        ));
      });
    };

    await renderBoth(meeting, false);
    const pop = await open(host.querySelector<HTMLButtonElement>("button.row-act")!);
    // Start a delayed popover addition ("roadmap").
    await act(async () => { pop.querySelector<HTMLButtonElement>(".org-add")!.click(); });

    // Open TagDialog while the popover write is still in flight (meeting.tags is still stale ["onboarding"]).
    await renderBoth(meeting, true);
    await flush();
    const dlg = document.querySelector<HTMLElement>(".mini-dialog")!;
    expect(dlg.textContent).toContain("#roadmap");

    // Release the popover write AND reconcile the fresh snapshot BEFORE clicking Save.
    releasePopoverWrite();
    await flush();
    const refreshed: FeedItem = { ...meeting, tags: ["onboarding", "roadmap"] };
    act(() => { reconcileSnapshotTags([refreshed], currentTagMutationGen()); });
    await renderBoth(refreshed, true);

    // Add "hiring" in TagDialog and click Save: all three tags must survive.
    const pick = [...dlg.querySelectorAll<HTMLButtonElement>(".tag-chip.ghost")].find((b) => b.textContent === "#hiring")!;
    await act(async () => { pick.click(); });
    const saveBtn = [...dlg.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Save")!;
    await act(async () => { saveBtn.click(); });
    await flush();

    const writes = calls.filter((c) => c.method === "org.setTags").map((c) => (c.params as { tags: string[] }).tags);
    expect(writes).toEqual([
      ["onboarding", "roadmap"],
      ["onboarding", "roadmap", "hiring"],
    ]);
    expect(onOpenChange).toHaveBeenCalledWith(false);
  });
});
