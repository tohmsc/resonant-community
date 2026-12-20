// @vitest-environment jsdom
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "../App";
import { MeetingsProvider } from "../meetings";
import { DEFAULT_SIDEBAR_ORDER } from "../sidebarOrder";
import { chooseProject, initialCollapsedSections, initialProjectChoices, isProjectExpanded } from "../sidebarDisclosure";
import type { HomeSnapshot } from "../bridge";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const DIRECTORIES = ["companies", "people", "tags"];
let root: Root | null = null;
let container: HTMLElement;
let calls: { method: string; params: Record<string, unknown> | null }[] = [];

function snapshot(extra: Partial<HomeSnapshot> = {}): HomeSnapshot {
  return {
    firstName: "Nik",
    wordsToday: 0,
    counts: { dictation: 3, meeting: 0, memo: 0, command: 0 },
    items: [],
    folders: [{ id: "f-vc", name: "VCs", count: 2 }],
    templates: [],
    rules: [{ id: "r1", folderId: "f-vc", kind: "company", value: "co_dom_sequoia.com" }],
    people: [{ key: "ann@x.com", name: "Ann", email: "ann@x.com", count: 1, lastAt: "2026-12-01T10:00:00Z" }],
    companies: [
      { id: "co_dom_sequoia.com", domain: "sequoia.com", name: "Sequoia", count: 4, people: 2, lastAt: "2026-12-02T10:00:00Z" },
      { id: "co_dom_accel.com", domain: "accel.com", name: "Accel", count: 2, people: 1, lastAt: "2026-12-01T10:00:00Z" },
    ],
    tags: [{ name: "pilot", count: 1 }],
    selfEmails: [],
    ownDomains: [],
    sidebarCollapsedSections: [],
    sidebarHiddenShortcuts: [],
    sidebarOrder: DEFAULT_SIDEBAR_ORDER,
    isRecording: false,
    recordingStartedAt: null,
    ...extra,
  } as HomeSnapshot;
}

const flush = () => new Promise((r) => setTimeout(r, 20));
const $ = <T extends HTMLElement = HTMLElement>(sel: string) => container.querySelector<T>(sel);
const section = (id: string) => $(`.nav-sec[data-ctx-id="${id}"]`)!;

async function click(el: HTMLElement | null | undefined) {
  await act(async () => { el!.click(); await flush(); });
}

async function mount(extra: Partial<HomeSnapshot> = {}) {
  window.webkit = {
    messageHandlers: {
      resonant: {
        postMessage: vi.fn(async (body: unknown) => {
          const { method, params } = body as (typeof calls)[number];
          calls.push({ method, params });
          if (method === "home.snapshot") return JSON.stringify(snapshot(extra));
          if (method === "meetings.today") return JSON.stringify({ calendarAccess: true, events: [], live: null });
          if (method === "settings.full") return JSON.stringify({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
          if (method === "vault.list") return JSON.stringify({ items: [], total: 0 });
          return JSON.stringify({ ok: true });
        }),
      },
    },
  };
  container = document.createElement("div");
  document.body.appendChild(container);
  root = createRoot(container);
  await act(async () => {
    root!.render(createElement(MeetingsProvider, null, createElement(App)));
    await flush();
  });
}

beforeEach(() => {
  calls = [];
  localStorage.clear();
  Element.prototype.scrollTo = () => undefined;
  vi.stubGlobal("matchMedia", (media: string) => ({ matches: true, media, addEventListener() {}, removeEventListener() {} }));
});

afterEach(async () => {
  await act(async () => { root?.unmount(); await flush(); });
  root = null;
  document.body.innerHTML = "";
  delete window.webkit;
  vi.unstubAllGlobals();
});

describe("sidebar footer", () => {
  it("is one row: your account, then Insights and Settings", async () => {
    await mount();
    expect(container.querySelectorAll(".side-foot")).toHaveLength(1);
    expect($(".side-foot > .who")?.textContent).toBe("NNik");
    const tools = [...container.querySelectorAll<HTMLElement>(".side-foot > .side-tools .side-tool")];
    expect(tools.map((t) => t.getAttribute("aria-label"))).toEqual(["Insights", "Settings"]);
    expect(tools.map((t) => t.dataset.tip)).toEqual(["Insights", "Settings"]);
    await click(tools[1]);
    expect($('.side-tool[aria-label="Settings"]')?.getAttribute("aria-current")).toBe("page");
    expect($(".side-foot > .who")).not.toBeNull();
  });

  it("keeps Vault, Support and Discord one menu away", async () => {
    await mount();
    await click($(".who"));
    const item = (label: string) => [...document.querySelectorAll<HTMLElement>('[role="menuitem"]')].find((el) => el.textContent === label);
    expect(document.querySelector(".who-h")?.textContent).toBe("NikOn this Mac");
    expect(item("Vault")).toBeDefined();
    expect(item("Support & Backup")).toBeDefined();
    await click(item("Discord community"));
    expect(calls.some((c) => c.method === "app.openCommunity")).toBe(true);
  });
});

describe("directory rows", () => {
  it("rest closed when nothing is saved, and open in place", async () => {
    await mount();
    expect(section("projects").hasAttribute("data-collapsed")).toBe(false);
    expect(section("projects").classList.contains("nav-sec-label")).toBe(true);
    for (const id of DIRECTORIES) {
      expect(section(id).hasAttribute("data-collapsed")).toBe(true);
      expect(section(id).classList.contains("nav-sec-row")).toBe(true);
      expect(section(id).querySelector(".nav-sec-ic svg")).not.toBeNull();
    }
    await click(section("people").querySelector<HTMLElement>(".nav-sec-toggle"));
    expect(section("people").hasAttribute("data-collapsed")).toBe(false);
    expect(section("companies").hasAttribute("data-collapsed")).toBe(true);
    expect(calls.find((c) => c.method === "ui.setSidebarPrefs")?.params).toEqual({ collapsedSections: ["companies", "tags"] });
    expect([...initialCollapsedSections()]).toEqual(["companies", "tags"]);
  });

  it("marks a closed directory that holds the page you are on", async () => {
    await mount();
    const toggle = () => section("people").querySelector<HTMLElement>(".nav-sec-toggle")!;
    await click(toggle());
    await click(section("people").querySelector<HTMLElement>("[data-person-key]"));
    expect(toggle().hasAttribute("aria-current")).toBe(false);
    await click(toggle());
    expect(toggle().getAttribute("aria-current")).toBe("true");
  });

  it("respects saved choices, including everything open", async () => {
    localStorage.setItem("resonant.sidebar.collapsed", "[]");
    expect(initialCollapsedSections().size).toBe(0);
    localStorage.clear();
    await mount({ sidebarCollapsedSections: ["projects"] });
    expect(section("projects").hasAttribute("data-collapsed")).toBe(true);
    for (const id of DIRECTORIES) expect(section(id).hasAttribute("data-collapsed")).toBe(false);
  });
});

describe("companies inside a project", () => {
  it("rest closed on Home and show while the project is open", async () => {
    await mount();
    const nested = () => $('ul[data-folder-companies="f-vc"]');
    expect(nested()).toBeNull();
    await click($('.nav-folder[data-folder-id="f-vc"] > button'));
    expect(nested()).not.toBeNull();
    await click(nested()!.querySelector<HTMLElement>("button"));
    expect(nested()?.querySelector("[aria-current='page']")).not.toBeNull();
    await click($('.nav [data-ctx-id="all"], nav[aria-label="Browse"] button'));
    expect(nested()).toBeNull();
  });

  it("keeps a single active highlight across nested and ungrouped companies", async () => {
    await mount({ sidebarCollapsedSections: ["companies", "people", "tags"] });
    const companiesToggle = () => section("companies").querySelector<HTMLElement>(".nav-sec-toggle")!;
    const vcButton = () => $('.nav-folder[data-folder-id="f-vc"] > button')!;
    const currentEls = () =>
      [...container.querySelectorAll<HTMLElement>(".side [aria-current]")].filter((el) => !el.closest("[inert]"));

    expect(section("companies").hasAttribute("data-collapsed")).toBe(true);
    await click(vcButton());
    const sequoiaBtn = $('ul[data-folder-companies="f-vc"] [data-company-id="co_dom_sequoia.com"] > button')!;
    await click(sequoiaBtn);
    expect(sequoiaBtn.getAttribute("aria-current")).toBe("page");
    expect(companiesToggle().hasAttribute("aria-current")).toBe(false);
    expect(container.querySelectorAll(".side [aria-current]")).toHaveLength(1);
    expect(currentEls()).toEqual([sequoiaBtn]);

    await click($('.nav-folder[data-folder-id="f-vc"] .nav-folder-toggle'));
    expect($('ul[data-folder-companies="f-vc"]')).toBeNull();
    expect(vcButton().getAttribute("aria-current")).toBe("true");
    expect(companiesToggle().hasAttribute("aria-current")).toBe(false);
    expect(container.querySelectorAll(".side [aria-current]")).toHaveLength(1);
    expect(currentEls()).toEqual([vcButton()]);

    await click(companiesToggle());
    const accelBtn = $('[data-company-id="co_dom_accel.com"] > button')!;
    await click(accelBtn);
    expect(accelBtn.getAttribute("aria-current")).toBe("page");
    expect(vcButton().hasAttribute("aria-current")).toBe(false);
    expect(companiesToggle().hasAttribute("aria-current")).toBe(false);
    expect(container.querySelectorAll(".side [aria-current]")).toHaveLength(1);
    expect(currentEls()).toEqual([accelBtn]);

    await click(companiesToggle());
    expect(companiesToggle().getAttribute("aria-current")).toBe("true");
    expect(accelBtn.closest("[inert]")).not.toBeNull();
    expect(currentEls()).toEqual([companiesToggle()]);
  });

  it("lets a choice win until it matches the resting state again", () => {
    expect(isProjectExpanded("a", "a", {})).toBe(true);
    expect(isProjectExpanded("a", null, {})).toBe(false);
    const kept = chooseProject("a", true, null, {});
    expect(isProjectExpanded("a", null, kept)).toBe(true);
    expect(chooseProject("a", false, null, kept)).toEqual({});
    localStorage.setItem("resonant.collapsedProjectCompanies.v1", '["a"]');
    expect(isProjectExpanded("a", "a", initialProjectChoices())).toBe(false);
  });
});

describe("floating canvas", () => {
  const css = readFileSync(resolve(dirname(fileURLToPath(import.meta.url)), "../styles.css"), "utf8");

  it("floats only beside an inline sidebar on a Mac, level with the 52px bar", () => {
    expect(css).toMatch(/:root:not\(\.platform-win\) \.win:not\(\.no-side\) > \.main \{[^}]*margin: var\(--s-2\) var\(--s-2\) var\(--s-2\) 0;[^}]*border-radius: max\(10px, calc\(var\(--win-radius, 22px\) - var\(--s-2\)\)\);/);
    expect(css).toMatch(/\.win:not\(\.no-side\) > \.main > \.titlebar \{ height: 44px;/);
    expect(css).toMatch(/\.fake-lights \{ position: fixed; top: 20px; left: 20px;/);
    expect(css).toMatch(/\.win\.no-side \.side \{[^}]*background: var\(--rail\);/);
  });

  it("keeps every breakpoint", () => {
    for (const q of ["@media (max-width: 899px)", "@media (max-width: 560px)", "@media (max-width: 1179px)",
      "@container feed (max-width: 640px)", "@container feed (max-width: 520px)", "@container feed (max-width: 400px)",
      "@container mc (max-width: 300px)", "@container mc (max-width: 200px)"]) expect(css).toContain(q);
  });

  it("reserves room for project options and keeps drop outlines above selected rows", () => {
    expect(css).toContain(".nav .nav-folder > button:first-child { padding-right: calc(var(--ctl-xs) + var(--s-2)); }");
    expect(css).toMatch(/\.nav \.nav-folder\.drop > button:first-child \{[^}]*box-shadow: inset 0 0 0 1\.5px var\(--ink\);/);
  });
});
