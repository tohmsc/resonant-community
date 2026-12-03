import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { CompanySummary, FolderSummary, HomeSnapshot, PersonSummary, SidebarOrder, SidebarSection, TagSummary } from "../bridge";
import { App } from "../App";
import { MeetingsProvider } from "../meetings";
import { AppContextMenuHost } from "../components/ContextMenu";
import { COMPANY_MIME, FOLDER_MIME, ITEM_MIME, SidebarLibrary, sidebarSortMenuEntries } from "../components/Organize";
import {
  applySidebarOrderUpdate,
  DEFAULT_SIDEBAR_ORDER,
  normalizeSidebarOrder,
  reorderIds,
  sortSidebarItems,
} from "../sidebarOrder";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const flush = async () => {
  for (let i = 0; i < 4; i += 1) await Promise.resolve();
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

function dispatchDrag(el: Element, type: string, dataTransfer: ReturnType<typeof createDataTransfer>, clientY = 0) {
  const event = new Event(type, { bubbles: true, cancelable: true });
  Object.defineProperty(event, "dataTransfer", { value: dataTransfer });
  Object.defineProperty(event, "clientY", { value: clientY });
  el.dispatchEvent(event);
}

describe("sidebarOrder logic", () => {
  const folders: FolderSummary[] = [
    { id: "leadership", name: "Team & Strategy", count: 1, builtIn: true, lastAt: "2026-11-28T12:00:00Z" },
    { id: "customers", name: "Customers", count: 3, builtIn: true, lastAt: "2026-11-26T10:00:00Z" },
    { id: "engineering", name: "Product & Eng", count: 0, builtIn: true, lastAt: null },
    { id: "one_on_ones", name: "1:1s", count: 2, builtIn: true, lastAt: "2026-11-27T09:00:00Z" },
  ];

  it("defaults folders and companies to A–Z, and people and tags to count", () => {
    expect(DEFAULT_SIDEBAR_ORDER.sort).toEqual({
      folders: "az",
      companies: "az",
      people: "count",
      tags: "count",
    });
  });

  it("sorts by A–Z, most recent (empty last), most meetings, and custom order", () => {
    const opts = {
      key: (f: FolderSummary) => f.id,
      name: (f: FolderSummary) => f.name,
      count: (f: FolderSummary) => f.count,
      lastAt: (f: FolderSummary) => f.lastAt,
    };

    expect(sortSidebarItems(folders, { ...opts, mode: "az", customOrder: [] }).map((f) => f.name)).toEqual([
      "1:1s",
      "Customers",
      "Product & Eng",
      "Team & Strategy",
    ]);

    expect(sortSidebarItems(folders, { ...opts, mode: "recent", customOrder: [] }).map((f) => f.id)).toEqual([
      "leadership",
      "one_on_ones",
      "customers",
      "engineering",
    ]);

    expect(sortSidebarItems(folders, { ...opts, mode: "count", customOrder: [] }).map((f) => f.id)).toEqual([
      "customers",
      "one_on_ones",
      "leadership",
      "engineering",
    ]);

    // Custom order places known keys first and appends unknown/new ones A–Z.
    expect(
      sortSidebarItems(folders, { ...opts, mode: "custom", customOrder: ["leadership", "engineering"] }).map((f) => f.id),
    ).toEqual(["leadership", "engineering", "one_on_ones", "customers"]);
  });

  it("keeps top active items when A–Z sorting with a limit", () => {
    const companies: CompanySummary[] = [
      { domain: "alpha.com", name: "Alpha", count: 1, people: 1, lastAt: "2026-11-20T10:00:00Z" },
      { domain: "zebra.com", name: "Zebra", count: 10, people: 3, lastAt: "2026-11-28T10:00:00Z" },
      { domain: "beta.com", name: "Beta", count: 5, people: 2, lastAt: "2026-11-27T10:00:00Z" },
    ];
    const sorted = sortSidebarItems(companies, {
      mode: "az",
      customOrder: [],
      limit: 2,
      key: (c) => c.domain,
      name: (c) => c.name,
      count: (c) => c.count,
      lastAt: (c) => c.lastAt,
    });
    expect(sorted.map((c) => c.domain)).toEqual(["beta.com", "zebra.com"]);
  });

  it("computes drag-and-drop reorderings and skips no-op drops", () => {
    const ids = ["a", "b", "c", "d"];
    expect(reorderIds(ids, "d", "a", "before")).toEqual(["d", "a", "b", "c"]);
    expect(reorderIds(ids, "a", "c", "after")).toEqual(["b", "c", "a", "d"]);
    expect(reorderIds(ids, "b", "b", "before")).toBeNull();
    expect(reorderIds(ids, "b", "c", "before")).toBeNull();
    expect(reorderIds(ids, "b", "a", "after")).toBeNull();
  });

  it("keeps a hidden item's slot when the visible rows are dragged", () => {
    let order: SidebarOrder = applySidebarOrderUpdate(DEFAULT_SIDEBAR_ORDER, { section: "companies", order: ["a.com", "b.com", "c.com"] });
    order = { ...order, hidden: { companies: ["a.com"], people: [] } };
    // Only b and c are visible; drag c above b.
    order = applySidebarOrderUpdate(order, { section: "companies", order: ["c.com", "b.com"] });
    expect(order.customOrder.companies).toEqual(["a.com", "c.com", "b.com"]);
  });

  it("preserves custom order when switching away and back", () => {
    let order: SidebarOrder = normalizeSidebarOrder(DEFAULT_SIDEBAR_ORDER);
    order = applySidebarOrderUpdate(order, { section: "folders", order: ["d", "a", "d", " "] });
    expect(order.sort.folders).toBe("custom");
    expect(order.customOrder.folders).toEqual(["d", "a"]);

    order = applySidebarOrderUpdate(order, { section: "folders", sort: "recent" });
    expect(order.sort.folders).toBe("recent");
    expect(order.customOrder.folders).toEqual(["d", "a"]);
  });

  it("aligns A–Z case and accent ordering with Swift localizedCaseInsensitiveCompare", () => {
    const items: FolderSummary[] = ["Caffe", "Café", "alpha", "cafe"].map((name, idx) => ({
      id: `f${idx}`,
      name,
      count: 0,
      builtIn: false,
      lastAt: null,
    }));
    const sorted = sortSidebarItems(items, {
      mode: "az",
      customOrder: [],
      key: (f) => f.id,
      name: (f) => f.name,
      count: (f) => f.count,
      lastAt: (f) => f.lastAt,
    });
    expect(sorted.map((f) => f.name)).toEqual(["alpha", "cafe", "Café", "Caffe"]);
  });
});

describe("SidebarLibrary drag-and-drop and right-click menus", () => {
  const sampleFolders: FolderSummary[] = [
    { id: "one_on_ones", name: "1:1s", count: 2, builtIn: true, lastAt: "2026-11-26T10:00:00Z" },
    { id: "customers", name: "Customers", count: 1, builtIn: true, lastAt: "2026-11-25T10:00:00Z" },
    { id: "custom_1", name: "Zebra", count: 0, builtIn: false, lastAt: null },
  ];
  const sampleCompanies: CompanySummary[] = [
    { domain: "acme.com", name: "Acme", count: 2, people: 2, lastAt: "2026-11-26T10:00:00Z" },
    { domain: "stripe.com", name: "Stripe", count: 1, people: 1, lastAt: "2026-11-28T10:00:00Z" },
  ];
  const samplePeople: PersonSummary[] = [
    { key: "amy@acme.com", name: "Amy", email: "amy@acme.com", domain: "acme.com", count: 2, lastAt: "2026-11-26T10:00:00Z" },
  ];
  const sampleTags: TagSummary[] = [
    { name: "hiring", count: 2, lastAt: "2026-11-26T10:00:00Z" },
  ];

  async function mountSidebar(onSidebarOrderChange = vi.fn(), onRename = vi.fn(), onDelete = vi.fn(), sidebarOrder: SidebarOrder = DEFAULT_SIDEBAR_ORDER, extra: Record<string, unknown> = {}) {
    const postMessage = vi.fn(async () => JSON.stringify({ ok: true }));
    window.webkit = { messageHandlers: { resonant: { postMessage } } };

    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    await act(async () => {
      root.render(
        createElement(AppContextMenuHost, {
          resolveMenu: (kind: string, id: string) => {
            const companies = (extra.companies as typeof sampleCompanies | undefined) ?? sampleCompanies;
            const people = (extra.people as typeof samplePeople | undefined) ?? samplePeople;
            const tags = (extra.tags as typeof sampleTags | undefined) ?? sampleTags;
            const hiddenCompanies = (extra.hiddenCompanies as typeof sampleCompanies | undefined) ?? [];
            const hiddenPeople = (extra.hiddenPeople as typeof samplePeople | undefined) ?? [];
            const onSetHidden = extra.onSetHidden as ((section: "companies" | "people", keys: string[], hidden: boolean) => void) | undefined;
            const onDeleteTag = extra.onDeleteTag as ((tag: { name: string; count: number }) => void) | undefined;
            const hiddenCompanyEntries = hiddenCompanies.length > 0
              ? [
                  { type: "separator" as const },
                  { type: "label" as const, label: "Hidden companies" },
                  ...hiddenCompanies.map((c) => ({
                    type: "item" as const,
                    label: `Show ${c.name}`,
                    onSelect: () => onSetHidden?.("companies", [c.id || c.domain], false),
                  })),
                  ...(hiddenCompanies.length > 1
                    ? [{ type: "item" as const, label: `Show all ${hiddenCompanies.length}`, onSelect: () => onSetHidden?.("companies", hiddenCompanies.map((c) => c.id || c.domain), false) }]
                    : []),
                ]
              : [];
            const hiddenPeopleEntries = hiddenPeople.length > 0
              ? [
                  { type: "separator" as const },
                  { type: "label" as const, label: "Hidden people" },
                  ...hiddenPeople.map((p) => ({
                    type: "item" as const,
                    label: `Show ${p.name}`,
                    onSelect: () => onSetHidden?.("people", [p.key], false),
                  })),
                  ...(hiddenPeople.length > 1
                    ? [{ type: "item" as const, label: `Show all ${hiddenPeople.length}`, onSelect: () => onSetHidden?.("people", hiddenPeople.map((p) => p.key), false) }]
                    : []),
                ]
              : [];
            if (kind === "project") {
              const folder = sampleFolders.find((f) => f.id === id);
              return folder
                ? {
                    entries: [
                      { type: "item" as const, label: "Rename…", onSelect: () => onRename(folder) },
                      { type: "item" as const, label: "Delete folder", danger: true, onSelect: () => onDelete(folder) },
                      { type: "separator" as const },
                      ...sidebarSortMenuEntries("folders", sidebarOrder, onSidebarOrderChange),
                    ],
                  }
                : null;
            }
            if (kind === "company") {
              const co = companies.find((c) => (c.id || c.domain) === id || c.domain === id);
              return co
                ? {
                    entries: [
                      { type: "item" as const, label: `Hide ${co.name}`, onSelect: () => onSetHidden?.("companies", [co.id || co.domain], true) },
                      { type: "separator" as const },
                      ...sidebarSortMenuEntries("companies", sidebarOrder, onSidebarOrderChange),
                      ...hiddenCompanyEntries,
                    ],
                  }
                : null;
            }
            if (kind === "person") {
              const person = people.find((p) => p.key === id);
              return person
                ? {
                    entries: [
                      { type: "item" as const, label: `Hide ${person.name}`, onSelect: () => onSetHidden?.("people", [person.key], true) },
                      { type: "separator" as const },
                      ...sidebarSortMenuEntries("people", sidebarOrder, onSidebarOrderChange),
                      ...hiddenPeopleEntries,
                    ],
                  }
                : null;
            }
            if (kind === "tag") {
              const tag = tags.find((t) => t.name === id);
              return tag
                ? {
                    entries: [
                      { type: "item" as const, label: "Delete tag…", danger: true, onSelect: () => onDeleteTag?.(tag) },
                      { type: "separator" as const },
                      ...sidebarSortMenuEntries("tags", sidebarOrder, onSidebarOrderChange),
                    ],
                  }
                : null;
            }
            const sec: SidebarSection | null =
              kind === "sidebar-section"
                ? (id === "projects" ? "folders" : id === "companies" || id === "people" || id === "tags" ? id : null)
                : null;
            if (!sec) return null;
            return {
              entries: [
                ...sidebarSortMenuEntries(sec, sidebarOrder, onSidebarOrderChange),
                ...(sec === "companies" ? hiddenCompanyEntries : sec === "people" ? hiddenPeopleEntries : []),
              ],
            };
          },
          children: createElement(SidebarLibrary, {
            folders: sampleFolders,
            companies: sampleCompanies,
            people: samplePeople,
            tags: sampleTags,
            scope: { type: "all" },
            setScope: vi.fn(),
            onNewFolder: vi.fn(),
            onRename,
            onDelete,
            sidebarOrder,
            onSidebarOrderChange,
            ...extra,
          }),
        }),
      );
      await flush();
    });

    return { container, postMessage, onSidebarOrderChange, onRename, onDelete };
  }

  it("reorders folders via drag-and-drop while keeping meeting drop-to-folder working", async () => {
    const { container, postMessage, onSidebarOrderChange } = await mountSidebar();
    const first = container.querySelector<HTMLElement>('[data-folder-id="one_on_ones"]')!;
    const last = container.querySelector<HTMLElement>('[data-folder-id="custom_1"]')!;

    vi.spyOn(first, "getBoundingClientRect").mockReturnValue({
      top: 0, bottom: 32, height: 32, left: 0, right: 200, width: 200, x: 0, y: 0, toJSON: () => ({}),
    });

    // Drag folder "Zebra" above "1:1s" (top half => clientY = 4).
    const folderDT = createDataTransfer();
    await act(async () => {
      dispatchDrag(last, "dragstart", folderDT);
      dispatchDrag(first, "dragover", folderDT, 4);
      dispatchDrag(first, "drop", folderDT, 4);
      dispatchDrag(last, "dragend", folderDT);
      await flush();
    });

    expect(folderDT.getData(FOLDER_MIME)).toBe("custom_1");
    expect(onSidebarOrderChange).toHaveBeenCalledWith({
      section: "folders",
      sort: "custom",
      order: ["custom_1", "one_on_ones", "customers"],
    });

    // Dragging a meeting row onto a folder still files it via org.addToFolder.
    onSidebarOrderChange.mockClear();
    const itemDT = createDataTransfer({ [ITEM_MIME]: "meeting-42" });
    await act(async () => {
      dispatchDrag(first, "dragover", itemDT, 16);
      dispatchDrag(first, "drop", itemDT, 16);
      await flush();
    });

    expect(postMessage).toHaveBeenCalledWith({
      method: "org.addToFolder",
      params: { itemId: "meeting-42", folderId: "one_on_ones" },
    });
    expect(onSidebarOrderChange).not.toHaveBeenCalled();
  });

  it("reorders companies via drag-and-drop", async () => {
    const { container, onSidebarOrderChange } = await mountSidebar();
    const acme = container.querySelector<HTMLElement>('[data-company-domain="acme.com"]')!;
    const stripe = container.querySelector<HTMLElement>('[data-company-domain="stripe.com"]')!;

    vi.spyOn(acme, "getBoundingClientRect").mockReturnValue({
      top: 0, bottom: 32, height: 32, left: 0, right: 200, width: 200, x: 0, y: 0, toJSON: () => ({}),
    });

    const dt = createDataTransfer();
    await act(async () => {
      dispatchDrag(stripe, "dragstart", dt);
      dispatchDrag(acme, "dragover", dt, 4);
      dispatchDrag(acme, "drop", dt, 4);
      dispatchDrag(stripe, "dragend", dt);
      await flush();
    });

    expect(dt.getData(COMPANY_MIME)).toBe("stripe.com");
    expect(onSidebarOrderChange).toHaveBeenCalledWith({
      section: "companies",
      sort: "custom",
      order: ["stripe.com", "acme.com"],
    });
  });

  it("opens right-click context menus to customize sorting on folders, companies, people, and tags", async () => {
    const { container, onSidebarOrderChange } = await mountSidebar();

    async function rightClickAndSelect(target: Element, label: string) {
      await act(async () => {
        target.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
        await flush();
      });
      const item = [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.textContent?.includes(label));
      expect(item, `Expected menu item "${label}"`).toBeTruthy();
      await act(async () => {
        item!.click();
        await flush();
      });
    }

    const folderRow = container.querySelector('[data-folder-id="custom_1"]')!;
    await rightClickAndSelect(folderRow, "Most recent meeting");
    expect(onSidebarOrderChange).toHaveBeenLastCalledWith({ section: "folders", sort: "recent" });

    const companyRow = container.querySelector('[data-company-domain="acme.com"]')!;
    await rightClickAndSelect(companyRow, "Most recent meeting");
    expect(onSidebarOrderChange).toHaveBeenLastCalledWith({ section: "companies", sort: "recent" });

    const peopleNav = container.querySelector('nav[aria-label="People"]')!;
    await rightClickAndSelect(peopleNav, "A to Z");
    expect(onSidebarOrderChange).toHaveBeenLastCalledWith({ section: "people", sort: "az" });

    const tagsNav = container.querySelector('nav[aria-label="Tags"]')!;
    await rightClickAndSelect(tagsNav, "Most recent");
    expect(onSidebarOrderChange).toHaveBeenLastCalledWith({ section: "tags", sort: "recent" });
  });

  it("shows a dragged order as the current sort instead of offering a custom option", async () => {
    const dragged = applySidebarOrderUpdate(DEFAULT_SIDEBAR_ORDER, { section: "folders", order: ["custom_1", "one_on_ones", "customers"] });
    const { container, onSidebarOrderChange } = await mountSidebar(vi.fn(), vi.fn(), vi.fn(), dragged);
    await act(async () => {
      container.querySelector('[data-folder-id="custom_1"]')!.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
    const labels = [...document.querySelectorAll<HTMLElement>(".menu .mi")].map((el) => el.textContent ?? "");
    expect(labels.some((l) => l.includes("Custom order"))).toBe(false);
    const yours = [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.textContent?.includes("Your order"))!;
    expect(yours.querySelector(".mi-check svg")).toBeTruthy();
    expect(document.querySelector(".menu .menu-hint")?.textContent).toContain("the way you dragged them");
    await act(async () => {
      yours.click();
      await flush();
    });
    expect(onSidebarOrderChange).not.toHaveBeenCalled();
  });

  it("lets built-in folders be deleted from the right-click menu", async () => {
    const { container, onDelete } = await mountSidebar();
    await act(async () => {
      container.querySelector('[data-folder-id="customers"]')!.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
    const del = [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.textContent?.includes("Delete folder"))!;
    expect(del).toBeTruthy();
    await act(async () => {
      del.click();
      await flush();
    });
    expect(onDelete).toHaveBeenCalledWith(expect.objectContaining({ id: "customers" }));
  });

  async function rightClick(target: Element) {
    await act(async () => {
      target.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
  }
  const menuItem = (label: string) => [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.textContent?.includes(label));

  it("hides a company or person from its right-click menu and shows hidden ones again from the section menu", async () => {
    const onSetHidden = vi.fn();
    const hiddenPeople: PersonSummary[] = [{ key: "bo@acme.com", name: "Bo", email: "bo@acme.com", domain: "acme.com", count: 1, lastAt: "2026-11-20T10:00:00Z" }];
    const { container } = await mountSidebar(vi.fn(), vi.fn(), vi.fn(), DEFAULT_SIDEBAR_ORDER, { onSetHidden, hiddenPeople });

    await rightClick(container.querySelector('[data-company-domain="acme.com"]')!);
    await act(async () => { menuItem("Hide Acme")!.click(); await flush(); });
    expect(onSetHidden).toHaveBeenLastCalledWith("companies", ["acme.com"], true);

    await rightClick(container.querySelector('[data-person-key="amy@acme.com"]')!);
    expect(menuItem("Hide Amy")).toBeTruthy();
    // The section menu lists hidden people with a way back.
    await act(async () => { menuItem("Show Bo")!.click(); await flush(); });
    expect(onSetHidden).toHaveBeenLastCalledWith("people", ["bo@acme.com"], false);
  });

  it("keeps a section's header when everything in it is hidden, so they can be shown again", async () => {
    const onSetHidden = vi.fn();
    const hiddenCompanies: CompanySummary[] = [
      { domain: "acme.com", name: "Acme", count: 2, people: 2, lastAt: "2026-11-26T10:00:00Z" },
      { domain: "stripe.com", name: "Stripe", count: 1, people: 1, lastAt: "2026-11-28T10:00:00Z" },
    ];
    const { container } = await mountSidebar(vi.fn(), vi.fn(), vi.fn(), DEFAULT_SIDEBAR_ORDER, { onSetHidden, companies: [], hiddenCompanies });
    const nav = container.querySelector('nav[aria-label="Companies"]')!;
    expect(nav.textContent).toContain("2 companies are hidden");
    await rightClick(nav);
    await act(async () => { menuItem("Show all 2")!.click(); await flush(); });
    expect(onSetHidden).toHaveBeenLastCalledWith("companies", ["acme.com", "stripe.com"], false);
  });

  it("offers Delete tag on a tag's right-click menu", async () => {
    const onDeleteTag = vi.fn();
    const { container } = await mountSidebar(vi.fn(), vi.fn(), vi.fn(), DEFAULT_SIDEBAR_ORDER, { onDeleteTag });
    await rightClick(container.querySelector('[data-tag-name="hiring"]')!);
    await act(async () => { menuItem("Delete tag")!.click(); await flush(); });
    expect(onDeleteTag).toHaveBeenCalledWith(expect.objectContaining({ name: "hiring" }));
  });

  it("does not start a folder drag when pointerdown originated on the folder options button", async () => {
    const { container, onSidebarOrderChange } = await mountSidebar();
    const first = container.querySelector<HTMLElement>('[data-folder-id="one_on_ones"]')!;
    const last = container.querySelector<HTMLElement>('[data-folder-id="custom_1"]')!;
    const moreBtn = last.querySelector<HTMLElement>(".nav-more")!;

    vi.spyOn(first, "getBoundingClientRect").mockReturnValue({
      top: 0, bottom: 32, height: 32, left: 0, right: 200, width: 200, x: 0, y: 0, toJSON: () => ({}),
    });

    const dt = createDataTransfer();
    let dragStartPrevented = false;
    await act(async () => {
      moreBtn.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
      const dragStart = new Event("dragstart", { bubbles: true, cancelable: true });
      Object.defineProperty(dragStart, "dataTransfer", { value: dt });
      last.dispatchEvent(dragStart);
      dragStartPrevented = dragStart.defaultPrevented;
      dispatchDrag(first, "drop", dt, 4);
      dispatchDrag(last, "dragend", dt);
      await flush();
    });

    expect(dragStartPrevented).toBe(true);
    expect(dt.getData(FOLDER_MIME)).toBe("");
    expect(onSidebarOrderChange).not.toHaveBeenCalled();
  });
});

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

describe("App capped company sort refresh gating", () => {
  it("waits for the authoritative top-8 companies before re-enabling drag and ignores stale snapshots", async () => {
    Object.defineProperty(window, "matchMedia", {
      writable: true,
      value: vi.fn((query: string) => ({
        matches: true,
        media: query,
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
      })),
    });

    // 9 companies: c1..c8 have higher counts, but c9 (Zeta) is the most recent.
    const allNine: CompanySummary[] = [
      { domain: "alpha.com", name: "Alpha", count: 9, people: 2, lastAt: "2026-11-20T10:00:00Z" },
      { domain: "bravo.com", name: "Bravo", count: 8, people: 2, lastAt: "2026-11-21T10:00:00Z" },
      { domain: "charlie.com", name: "Charlie", count: 7, people: 2, lastAt: "2026-11-22T10:00:00Z" },
      { domain: "delta.com", name: "Delta", count: 6, people: 2, lastAt: "2026-11-23T10:00:00Z" },
      { domain: "echo.com", name: "Echo", count: 5, people: 2, lastAt: "2026-11-24T10:00:00Z" },
      { domain: "foxtrot.com", name: "Foxtrot", count: 4, people: 2, lastAt: "2026-11-25T10:00:00Z" },
      { domain: "golf.com", name: "Golf", count: 3, people: 2, lastAt: "2026-11-26T10:00:00Z" },
      { domain: "hotel.com", name: "Hotel", count: 2, people: 2, lastAt: "2026-11-27T10:00:00Z" },
      { domain: "zeta.com", name: "Zeta", count: 1, people: 1, lastAt: "2026-11-30T10:00:00Z" },
    ];

    let serverOrder: SidebarOrder = normalizeSidebarOrder(DEFAULT_SIDEBAR_ORDER);
    const makeSnapshot = (order: SidebarOrder): HomeSnapshot => ({
      firstName: "Ada",
      wordsToday: 10,
      counts: { dictation: 0, meeting: 9, memo: 0 },
      items: [],
      folders: [],
      companies: sortSidebarItems(allNine, {
        mode: order.sort.companies,
        customOrder: order.customOrder.companies,
        limit: 8,
        key: (c) => c.domain,
        name: (c) => c.name,
        count: (c) => c.count,
        lastAt: (c) => c.lastAt,
      }),
      people: [],
      tags: [],
      sidebarOrder: normalizeSidebarOrder(order),
      isRecording: false,
      recordingStartedAt: null,
    });

    const snapshotQueue: ReturnType<typeof deferred<HomeSnapshot>>[] = [];
    const orderCalls: unknown[] = [];
    let snapshotCount = 0;

    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (body: unknown) => {
            const { method, params } = body as { method: string; params: Record<string, unknown> | null };
            if (method === "home.snapshot") {
              snapshotCount += 1;
              if (snapshotCount === 1) return JSON.stringify(makeSnapshot(serverOrder));
              const d = deferred<HomeSnapshot>();
              snapshotQueue.push(d);
              return JSON.stringify(await d.promise);
            }
            if (method === "org.setSidebarOrder") {
              orderCalls.push(params);
              serverOrder = applySidebarOrderUpdate(serverOrder, params as { section: "companies"; sort?: "recent" | "custom"; order?: string[] });
              return JSON.stringify({ ok: true, sidebarOrder: normalizeSidebarOrder(serverOrder) });
            }
            if (method === "meetings.today") return JSON.stringify({ calendarAccess: true, events: [], live: null });
            if (method === "settings.full") return JSON.stringify({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
            return JSON.stringify({ ok: true });
          }),
        },
      },
    };

    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    // Initially A–Z top 8 omits Zeta (9th by count).
    expect(container.querySelector('[data-company-domain="zeta.com"]')).toBeNull();
    expect(container.querySelector<HTMLElement>('[data-company-domain="alpha.com"]')?.draggable).toBe(true);

    // Start an older background snapshot before switching sort mode.
    await act(async () => {
      window.__resonantPush?.("feed.changed", null);
      await flush();
    });
    expect(snapshotQueue.length).toBe(1);
    const staleSnapshot = snapshotQueue[0]!;

    // Right-click Companies and switch to "Most recent meeting".
    const alphaRow = container.querySelector<HTMLElement>('[data-company-domain="alpha.com"]')!;
    await act(async () => {
      alphaRow.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
    const recentItem = [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.textContent?.includes("Most recent meeting"))!;
    await act(async () => {
      recentItem.click();
      await flush();
    });

    // While the refreshed snapshot is still pending, company dragging is disabled.
    // The menu has no "custom" choice to persist the stale 8: dragging is the only way in.
    expect(container.querySelector<HTMLElement>('[data-company-domain="alpha.com"]')?.draggable).toBe(false);
    expect(snapshotQueue.length).toBe(2);

    await act(async () => {
      alphaRow.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
    expect([...document.querySelectorAll<HTMLElement>(".menu .mi")].some((el) => /Custom order|Your order/.test(el.textContent ?? ""))).toBe(false);
    expect(document.querySelector(".menu .menu-hint")?.textContent).toContain("Drag companies");
    expect(orderCalls).toHaveLength(1);

    // Resolve the stale pre-mutation snapshot: it must NOT re-enable drag or overwrite state.
    await act(async () => {
      staleSnapshot.resolve(makeSnapshot(normalizeSidebarOrder(DEFAULT_SIDEBAR_ORDER)));
      await flush();
    });
    expect(container.querySelector<HTMLElement>('[data-company-domain="alpha.com"]')?.draggable).toBe(false);

    // Attempting a drag while pending must NOT persist the stale 8.
    const dtBlocked = createDataTransfer({ [COMPANY_MIME]: "hotel.com" });
    await act(async () => {
      dispatchDrag(alphaRow, "drop", dtBlocked, 2);
      await flush();
    });
    expect(orderCalls).toHaveLength(1);

    // Resolve the authoritative refreshed snapshot: Zeta is now #1 and drag re-enables!
    await act(async () => {
      snapshotQueue[1]!.resolve(makeSnapshot(serverOrder));
      await flush();
    });
    const zetaRow = container.querySelector<HTMLElement>('[data-company-domain="zeta.com"]')!;
    const hotelRow = container.querySelector<HTMLElement>('[data-company-domain="hotel.com"]')!;
    expect(zetaRow).toBeTruthy();
    expect(zetaRow.draggable).toBe(true);

    vi.spyOn(zetaRow, "getBoundingClientRect").mockReturnValue({
      top: 0, bottom: 32, height: 32, left: 0, right: 200, width: 200, x: 0, y: 0, toJSON: () => ({}),
    });
    const dtAllowed = createDataTransfer();
    await act(async () => {
      dispatchDrag(hotelRow, "dragstart", dtAllowed);
      dispatchDrag(zetaRow, "dragover", dtAllowed, 2);
      dispatchDrag(zetaRow, "drop", dtAllowed, 2);
      dispatchDrag(hotelRow, "dragend", dtAllowed);
      await flush();
    });

    expect(orderCalls).toHaveLength(2);
    expect(orderCalls[1]).toEqual({
      section: "companies",
      sort: "custom",
      order: ["hotel.com", "zeta.com", "golf.com", "foxtrot.com", "echo.com", "delta.com", "charlie.com", "bravo.com"],
    });
  });

  it("offers retry to unlock drag after a failed refresh and surfaces save errors on rollback", async () => {
    Object.defineProperty(window, "matchMedia", {
      writable: true,
      value: vi.fn((query: string) => ({
        matches: true,
        media: query,
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
      })),
    });

    const companies: CompanySummary[] = [
      { domain: "alpha.com", name: "Alpha", count: 3, people: 2, lastAt: "2026-11-20T10:00:00Z" },
      { domain: "zeta.com", name: "Zeta", count: 1, people: 1, lastAt: "2026-11-30T10:00:00Z" },
    ];
    const folders: FolderSummary[] = [
      { id: "a", name: "Alpha", count: 1, builtIn: true, lastAt: "2026-11-20T10:00:00Z" },
      { id: "b", name: "Beta", count: 2, builtIn: true, lastAt: "2026-11-30T10:00:00Z" },
    ];
    let serverOrder: SidebarOrder = normalizeSidebarOrder(DEFAULT_SIDEBAR_ORDER);
    let snapshotCalls = 0;
    let failNextSnapshot = false;
    let failNextOrderWrite = false;

    const makeSnap = (): HomeSnapshot => ({
      firstName: "Ada",
      wordsToday: 10,
      counts: { dictation: 0, meeting: 2, memo: 0 },
      items: [],
      folders: sortSidebarItems(folders, { mode: serverOrder.sort.folders, customOrder: serverOrder.customOrder.folders, key: (f) => f.id, name: (f) => f.name, count: (f) => f.count, lastAt: (f) => f.lastAt }),
      companies: sortSidebarItems(companies, { mode: serverOrder.sort.companies, customOrder: serverOrder.customOrder.companies, limit: 8, key: (c) => c.domain, name: (c) => c.name, count: (c) => c.count, lastAt: (c) => c.lastAt }),
      people: [],
      tags: [],
      sidebarOrder: normalizeSidebarOrder(serverOrder),
      isRecording: false,
      recordingStartedAt: null,
    });

    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (body: unknown) => {
            const { method, params } = body as { method: string; params: Record<string, unknown> | null };
            if (method === "home.snapshot") {
              snapshotCalls += 1;
              if (failNextSnapshot) {
                failNextSnapshot = false;
                throw new Error("Temporary snapshot failure");
              }
              return JSON.stringify(makeSnap());
            }
            if (method === "org.setSidebarOrder") {
              if (failNextOrderWrite) {
                failNextOrderWrite = false;
                throw new Error("Couldn’t save that change. Try again.");
              }
              serverOrder = applySidebarOrderUpdate(serverOrder, params as { section: "companies" | "folders"; sort?: "recent" | "custom"; order?: string[] });
              return JSON.stringify({ ok: true, sidebarOrder: normalizeSidebarOrder(serverOrder) });
            }
            if (method === "meetings.today") return JSON.stringify({ calendarAccess: true, events: [], live: null });
            if (method === "settings.full") return JSON.stringify({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
            return JSON.stringify({ ok: true });
          }),
        },
      },
    };

    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    // 1. Failed refresh after capped company sort leaves drag locked and shows a Retry action.
    failNextSnapshot = true;
    const alphaCompany = container.querySelector<HTMLElement>('[data-company-domain="alpha.com"]')!;
    await act(async () => {
      alphaCompany.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
    const recentOption = [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.textContent?.includes("Most recent meeting"))!;
    await act(async () => {
      recentOption.click();
      await flush();
    });

    expect(container.querySelector<HTMLElement>('[data-company-domain="alpha.com"]')?.draggable).toBe(false);
    const alertBeforeRetry = container.querySelector<HTMLElement>('.nav-err[role="alert"]');
    expect(alertBeforeRetry?.textContent).toContain("Couldn’t refresh sidebar order.");
    const retryBtn = container.querySelector<HTMLButtonElement>(".nav-err-btn")!;
    expect(retryBtn).toBeTruthy();

    // Clicking Retry succeeds, clears the error, and re-enables drag with the refreshed order.
    await act(async () => {
      retryBtn.click();
      await flush();
    });
    expect(container.querySelector('.nav-err[role="alert"]')).toBeNull();
    const companyOrder = [...container.querySelectorAll<HTMLElement>("[data-company-domain]")].map((el) => el.dataset.companyDomain);
    expect(companyOrder).toEqual(["zeta.com", "alpha.com"]);
    expect(container.querySelector<HTMLElement>('[data-company-domain="zeta.com"]')?.draggable).toBe(true);

    // 2. Failed preference write rolls back locally even when the follow-up snapshot also rejects.
    failNextOrderWrite = true;
    failNextSnapshot = true;
    const folderA = container.querySelector<HTMLElement>('[data-folder-id="a"]')!;
    const folderB = container.querySelector<HTMLElement>('[data-folder-id="b"]')!;
    vi.spyOn(folderA, "getBoundingClientRect").mockReturnValue({
      top: 0, bottom: 32, height: 32, left: 0, right: 200, width: 200, x: 0, y: 0, toJSON: () => ({}),
    });
    const dt = createDataTransfer();
    await act(async () => {
      dispatchDrag(folderB, "dragstart", dt);
      dispatchDrag(folderA, "dragover", dt, 4);
      dispatchDrag(folderA, "drop", dt, 4);
      dispatchDrag(folderB, "dragend", dt);
      await flush();
    });

    const saveAlert = container.querySelector<HTMLElement>('.nav-err[role="alert"]');
    expect(saveAlert?.textContent).toContain("Couldn’t save that change. Try again.");
    const rolledBackFolders = [...container.querySelectorAll<HTMLElement>("[data-folder-id]")].map((el) => el.dataset.folderId);
    expect(rolledBackFolders).toEqual(["a", "b"]);
    expect(snapshotCalls).toBeGreaterThanOrEqual(4);
  });

  it("shows Retry when a feed.changed refresh supersedes the post-save refresh and rejects", async () => {
    Object.defineProperty(window, "matchMedia", {
      writable: true,
      value: vi.fn((query: string) => ({
        matches: true,
        media: query,
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
      })),
    });

    const companies: CompanySummary[] = [
      { domain: "alpha.com", name: "Alpha", count: 3, people: 2, lastAt: "2026-11-20T10:00:00Z" },
      { domain: "zeta.com", name: "Zeta", count: 1, people: 1, lastAt: "2026-11-30T10:00:00Z" },
    ];
    let serverOrder: SidebarOrder = normalizeSidebarOrder(DEFAULT_SIDEBAR_ORDER);
    const makeSnap = (): HomeSnapshot => ({
      firstName: "Ada",
      wordsToday: 10,
      counts: { dictation: 0, meeting: 2, memo: 0 },
      items: [],
      folders: [],
      companies: sortSidebarItems(companies, { mode: serverOrder.sort.companies, customOrder: serverOrder.customOrder.companies, limit: 8, key: (c) => c.domain, name: (c) => c.name, count: (c) => c.count, lastAt: (c) => c.lastAt }),
      people: [],
      tags: [],
      sidebarOrder: normalizeSidebarOrder(serverOrder),
      isRecording: false,
      recordingStartedAt: null,
    });

    let snapshotCount = 0;
    const queued: ReturnType<typeof deferred<HomeSnapshot>>[] = [];

    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (body: unknown) => {
            const { method, params } = body as { method: string; params: Record<string, unknown> | null };
            if (method === "home.snapshot") {
              snapshotCount += 1;
              if (snapshotCount === 1 || snapshotCount >= 4) return JSON.stringify(makeSnap());
              const d = deferred<HomeSnapshot>();
              queued.push(d);
              return JSON.stringify(await d.promise);
            }
            if (method === "org.setSidebarOrder") {
              serverOrder = applySidebarOrderUpdate(serverOrder, params as { section: "companies"; sort?: "recent" | "custom"; order?: string[] });
              return JSON.stringify({ ok: true, sidebarOrder: normalizeSidebarOrder(serverOrder) });
            }
            if (method === "meetings.today") return JSON.stringify({ calendarAccess: true, events: [], live: null });
            if (method === "settings.full") return JSON.stringify({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
            return JSON.stringify({ ok: true });
          }),
        },
      },
    };

    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    // Switch Companies to "Most recent meeting" -> queues post-save snapshot (queued[0]).
    const alphaCompany = container.querySelector<HTMLElement>('[data-company-domain="alpha.com"]')!;
    await act(async () => {
      alphaCompany.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
    const recentOption = [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.textContent?.includes("Most recent meeting"))!;
    await act(async () => {
      recentOption.click();
      await flush();
    });
    expect(queued).toHaveLength(1);

    // A feed.changed push starts a newer snapshot (queued[1]) while queued[0] is in flight.
    await act(async () => {
      window.__resonantPush?.("feed.changed", null);
      await flush();
    });
    expect(queued).toHaveLength(2);

    // Resolve the older post-save refresh (discarded), then reject the newer push refresh.
    await act(async () => {
      queued[0]!.resolve(makeSnap());
      queued[1]!.reject(new Error("Push snapshot failed"));
      await flush();
    });

    // Drag stays disabled and Retry is shown.
    expect(container.querySelector<HTMLElement>('[data-company-domain="alpha.com"]')?.draggable).toBe(false);
    const retryBtn = container.querySelector<HTMLButtonElement>(".nav-err-btn")!;
    expect(retryBtn).toBeTruthy();

    // Clicking Retry runs snapshot #4 (succeeds), clears the alert, and restores dragging.
    await act(async () => {
      retryBtn.click();
      await flush();
    });
    expect(container.querySelector('.nav-err[role="alert"]')).toBeNull();
    expect(container.querySelector<HTMLElement>('[data-company-domain="zeta.com"]')?.draggable).toBe(true);
  });

  it("rolls back only the failed section without clobbering a concurrent sort on another section", async () => {
    Object.defineProperty(window, "matchMedia", {
      writable: true,
      value: vi.fn((query: string) => ({
        matches: true,
        media: query,
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
      })),
    });

    const folders: FolderSummary[] = [
      { id: "a", name: "Alpha", count: 1, builtIn: true, lastAt: "2026-11-20T10:00:00Z" },
      { id: "b", name: "Beta", count: 2, builtIn: true, lastAt: "2026-11-30T10:00:00Z" },
    ];
    const tags: TagSummary[] = [
      { name: "zeta", count: 3, lastAt: "2026-11-20T10:00:00Z" },
      { name: "alpha", count: 1, lastAt: "2026-11-30T10:00:00Z" },
    ];
    let serverOrder: SidebarOrder = normalizeSidebarOrder(DEFAULT_SIDEBAR_ORDER);
    const makeSnap = (): HomeSnapshot => ({
      firstName: "Ada",
      wordsToday: 10,
      counts: { dictation: 0, meeting: 2, memo: 0 },
      items: [],
      folders: sortSidebarItems(folders, { mode: serverOrder.sort.folders, customOrder: serverOrder.customOrder.folders, key: (f) => f.id, name: (f) => f.name, count: (f) => f.count, lastAt: (f) => f.lastAt }),
      companies: [],
      people: [],
      tags: sortSidebarItems(tags, { mode: serverOrder.sort.tags, customOrder: serverOrder.customOrder.tags, key: (t) => t.name, name: (t) => t.name, count: (t) => t.count, lastAt: (t) => t.lastAt }),
      sidebarOrder: normalizeSidebarOrder(serverOrder),
      isRecording: false,
      recordingStartedAt: null,
    });

    const tagSave = deferred<{ ok: boolean; sidebarOrder: SidebarOrder }>();
    const folderSave = deferred<never>();
    let snapshotCount = 0;

    window.webkit = {
      messageHandlers: {
        resonant: {
          postMessage: vi.fn(async (body: unknown) => {
            const { method, params } = body as { method: string; params: Record<string, unknown> | null };
            if (method === "home.snapshot") {
              snapshotCount += 1;
              if (snapshotCount === 1) return JSON.stringify(makeSnap());
              throw new Error("Rollback snapshot failed");
            }
            if (method === "org.setSidebarOrder") {
              if (params?.section === "tags") return JSON.stringify(await tagSave.promise);
              if (params?.section === "folders") return JSON.stringify(await folderSave.promise);
            }
            if (method === "meetings.today") return JSON.stringify({ calendarAccess: true, events: [], live: null });
            if (method === "settings.full") return JSON.stringify({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
            return JSON.stringify({ ok: true });
          }),
        },
      },
    };

    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    activeRoot = root;
    activeContainer = container;

    await act(async () => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
      await flush();
    });

    // 1. Start a tag sort switch to "A to Z" (in flight).
    const tagsNav = container.querySelector('nav[aria-label="Tags"]')!;
    await act(async () => {
      tagsNav.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
    const azTagItem = [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.textContent?.includes("A to Z"))!;
    await act(async () => {
      azTagItem.click();
      await flush();
    });

    // 2. While tag sort is awaiting acknowledgement, drag folder B above A (fails, and rollback snapshot also fails).
    const folderA = container.querySelector<HTMLElement>('[data-folder-id="a"]')!;
    const folderB = container.querySelector<HTMLElement>('[data-folder-id="b"]')!;
    vi.spyOn(folderA, "getBoundingClientRect").mockReturnValue({
      top: 0, bottom: 32, height: 32, left: 0, right: 200, width: 200, x: 0, y: 0, toJSON: () => ({}),
    });
    const dt = createDataTransfer();
    await act(async () => {
      dispatchDrag(folderB, "dragstart", dt);
      dispatchDrag(folderA, "dragover", dt, 4);
      dispatchDrag(folderA, "drop", dt, 4);
      dispatchDrag(folderB, "dragend", dt);
      await flush();
    });

    await act(async () => {
      folderSave.reject(new Error("Couldn’t save that change. Try again."));
      await flush();
    });

    // Folders rolled back to ["a", "b"], while Tags kept its A–Z order and checked preference.
    expect([...container.querySelectorAll<HTMLElement>("[data-folder-id]")].map((el) => el.dataset.folderId)).toEqual(["a", "b"]);

    // Resolve the tag save too.
    serverOrder = applySidebarOrderUpdate(serverOrder, { section: "tags", sort: "az" });
    await act(async () => {
      tagSave.resolve({ ok: true, sidebarOrder: normalizeSidebarOrder(serverOrder) });
      await flush();
    });

    // Re-opening the Tags context menu still shows "A to Z" checked (not reverted to "Most used").
    await act(async () => {
      tagsNav.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 40 }));
      await flush();
    });
    const checkedTagItem = [...document.querySelectorAll<HTMLElement>(".menu .mi")].find((el) => el.getAttribute("aria-checked") === "true");
    expect(checkedTagItem?.textContent).toContain("A to Z");
  });
});

describe("Sidebar company identity interoperability (ASTRA Round 22)", () => {
  it("preserves a legacy domain slot in customOrder when the promoted custom ID is hidden and visible rows reorder", () => {
    const start: SidebarOrder = {
      ...DEFAULT_SIDEBAR_ORDER,
      sort: { ...DEFAULT_SIDEBAR_ORDER.sort, companies: "custom" },
      customOrder: { ...DEFAULT_SIDEBAR_ORDER.customOrder, companies: ["alpha.com", "acme.com", "zeta.com"] },
      hidden: { companies: ["co_custom_acme"], people: [] },
    };
    const canonical = (raw: string) => {
      const k = raw.trim().toLowerCase();
      return k === "acme.com" || k === "co_dom_acme.com" || k === "co_custom_acme" ? "co_custom_acme" : k.replace(/^co_dom_/, "");
    };
    const updated = applySidebarOrderUpdate(
      start,
      { section: "companies", sort: "custom", order: ["co_dom_zeta.com", "co_dom_alpha.com"] },
      { canonicalCompanyKey: canonical },
    );
    expect(updated.customOrder.companies).toEqual(["co_dom_zeta.com", "acme.com", "co_dom_alpha.com"]);
  });

  it("mock bridge migrates hidden.companies on primary-domain removal and preserves hidden destination on merge retry", async () => {
    delete window.webkit;
    vi.resetModules();
    const { call } = await import("../bridge");
    const initial = await call("home.snapshot");
    const initialCompanies = initial.companies ?? [];
    expect(initialCompanies.length).toBeGreaterThanOrEqual(2);
    const [coA, coB] = initialCompanies;
    const cidA = coA!.id || `co_dom_${coA!.domain}`;
    const cidB = coB!.id || `co_dom_${coB!.domain}`;

    // Before any companyLinks entry exists for coA, merging bare domain into co_dom_<domain> is a strict no-op.
    await call("org.setSidebarOrder", { section: "companies", sort: "custom", order: [cidA, cidB] });
    await call("org.setHidden", { section: "companies", keys: [cidA], hidden: true });
    await call("org.mergeCompanies", { fromId: coA!.domain, intoId: cidA });
    const afterSameSpellingMerge = await call("home.snapshot");
    expect((afterSameSpellingMerge.hiddenCompanies ?? []).some((c) => (c.id || c.domain) === cidA)).toBe(true);
    expect(afterSameSpellingMerge.sidebarOrder?.hidden?.companies).toContain(cidA);
    expect(afterSameSpellingMerge.sidebarOrder?.customOrder.companies).toContain(cidA);
    await call("org.setHidden", { section: "companies", keys: [cidA], hidden: false });

    // Give coB a second domain, hide coB, then remove its primary domain.
    await call("org.addCompanyDomain", { companyId: cidB, domain: "extra-b.example" });
    await call("org.setSidebarOrder", { section: "companies", sort: "custom", order: [cidA, cidB] });
    await call("org.setHidden", { section: "companies", keys: [cidB], hidden: true });
    const removed = await call("org.removeCompanyDomain", { companyId: cidB, domain: coB!.domain });
    const survivingB = removed.companyId ?? "co_dom_extra-b.example";

    const afterRemove = await call("home.snapshot");
    expect((afterRemove.hiddenCompanies ?? []).some((c) => (c.id || c.domain) === survivingB)).toBe(true);
    expect((afterRemove.companies ?? []).some((c) => (c.id || c.domain) === survivingB)).toBe(false);
    expect(afterRemove.sidebarOrder?.hidden?.companies).toContain(survivingB);
    expect(afterRemove.sidebarOrder?.hidden?.companies).not.toContain(coB!.domain);

    // Merge coA into hidden survivingB twice; retry must be a strict no-op preserving hidden & custom slot.
    await call("org.mergeCompanies", { fromId: cidA, intoId: survivingB });
    await call("org.mergeCompanies", { fromId: cidA, intoId: survivingB });

    const afterRetry = await call("home.snapshot");
    expect((afterRetry.hiddenCompanies ?? []).some((c) => (c.id || c.domain) === survivingB)).toBe(true);
    expect((afterRetry.companies ?? []).some((c) => (c.id || c.domain) === survivingB)).toBe(false);
    expect(afterRetry.sidebarOrder?.hidden?.companies).toContain(survivingB);
    expect(afterRetry.sidebarOrder?.customOrder.companies).toContain(survivingB);
  });
});
