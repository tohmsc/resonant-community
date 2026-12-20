import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";

vi.mock("../bridge", async () => {
  const actual = await vi.importActual<typeof import("../bridge")>("../bridge");
  return { ...actual, call: vi.fn().mockResolvedValue({}), onPush: vi.fn().mockReturnValue(() => {}) };
});

import {
  LEGACY_SETTINGS_ROUTES,
  resolveSettingsRoute,
  revealAnchor,
  SETTINGS_PAGES,
  settingsRouteFromNav,
  settingsRouteFromSearch,
  type SettingsPage,
} from "../settingsNav";
import { SettingsScreen } from "../screens/Settings";

// Every Settings id an older link, `?settings=`, or a `nav.open` push from Swift
// or Windows may name still lands on the right page and section after the
// move to six flat pages.

const __dirname = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(__dirname, "../../..");

/** The 16 ids SettingsPage has always had, and where each lands now. */
const EXPECTED: Record<SettingsPage, { page: string; anchor: string | null; openAdvanced?: boolean }> = {
  overview: { page: "general", anchor: null },
  general: { page: "general", anchor: null },
  labs: { page: "general", anchor: "sec-labs", openAdvanced: true },
  dictation: { page: "dictation", anchor: null },
  "speech-models": { page: "speech-models", anchor: null },
  memos: { page: "dictation", anchor: "sec-memos" },
  writing: { page: "dictation", anchor: "sec-writing-style" },
  meetings: { page: "meetings", anchor: null },
  indicators: { page: "indicators", anchor: null },
  commands: { page: "ai", anchor: "sec-voice-commands" },
  privacy: { page: "privacy", anchor: null },
  ai: { page: "ai", anchor: null },
  vocabulary: { page: "vocabulary", anchor: null },
  mcp: { page: "ai", anchor: "sec-ai-apps" },
  account: { page: "general", anchor: "sec-help" },
  diagnostics: { page: "general", anchor: "sec-diagnostic-report", openAdvanced: true },
};

/** Section names Swift and Windows send that were never page ids. */
const ALIASES: Record<string, { page: string; anchor: string | null }> = {
  "ai-apps": { page: "ai", anchor: "sec-ai-apps" },
  support: { page: "general", anchor: "sec-help" },
  backup: { page: "general", anchor: "sec-help" },
  models: { page: "speech-models", anchor: null },
  speech: { page: "speech-models", anchor: null },
  dictionary: { page: "vocabulary", anchor: null },
  indicator: { page: "indicators", anchor: null },
  "dictation-indicator": { page: "indicators", anchor: null },
  "meeting-indicator": { page: "indicators", anchor: null },
};

describe("every Settings page id still routes", () => {
  it("keeps all 16 ids in the SettingsPage union", () => {
    expect(SETTINGS_PAGES.map((p) => p.id).sort()).toEqual(Object.keys(EXPECTED).sort());
  });

  it.each(Object.entries(EXPECTED))("%s lands on its page and section", (id, want) => {
    const r = resolveSettingsRoute(id);
    expect(r.page).toBe(want.page);
    expect(r.anchor).toBe(want.anchor);
    expect(r.openAdvanced).toBe(Boolean(want.openAdvanced));
  });

  it.each(Object.entries(ALIASES))("section alias %s lands where it used to", (id, want) => {
    expect(resolveSettingsRoute(id)).toMatchObject(want);
  });

  it("routes every legacy table entry to a rendered page", () => {
    for (const [id, r] of Object.entries(LEGACY_SETTINGS_ROUTES)) {
      expect(["dictation", "meetings", "indicators", "ai", "privacy", "general", "speech-models", "vocabulary"]).toContain(r.page);
      expect(resolveSettingsRoute(id).page).toBe(r.page);
    }
  });

  it("lets an explicit anchor win, maps the old #diagnostics anchor, and sends unknown ids to General", () => {
    expect(resolveSettingsRoute("writing", "smart-links")).toEqual({ page: "dictation", anchor: "smart-links", openAdvanced: false });
    expect(resolveSettingsRoute("account", "diagnostics")).toMatchObject({ page: "general", anchor: "sec-diagnostic-report" });
    expect(resolveSettingsRoute("nope")).toEqual({ page: "general", anchor: null, openAdvanced: false });
    expect(resolveSettingsRoute(null)).toMatchObject({ page: "general" });
  });
});

describe("?settings= deep links", () => {
  it.each([...Object.entries(EXPECTED), ...Object.entries(ALIASES)])("?settings=%s", (id, want) => {
    expect(settingsRouteFromSearch(`?settings=${id}`)).toMatchObject({ page: want.page, anchor: want.anchor });
  });

  it("keeps ?vocabulary and ?mcp, honours &anchor=, and ignores URLs without Settings", () => {
    expect(settingsRouteFromSearch("?vocabulary")).toMatchObject({ page: "vocabulary" });
    expect(settingsRouteFromSearch("?mcp")).toMatchObject({ page: "ai", anchor: "sec-ai-apps" });
    expect(settingsRouteFromSearch("?settings=privacy&anchor=sec-telemetry")).toMatchObject({ page: "privacy", anchor: "sec-telemetry" });
    expect(settingsRouteFromSearch("?settings=labs&platform=win")).toMatchObject({ page: "general", anchor: "sec-labs" });
    expect(settingsRouteFromSearch("?vault")).toBeNull();
    expect(settingsRouteFromSearch("")).toBeNull();
  });
});

describe("nav.open pushes", () => {
  /** Every route Swift (AppNavigation.swift, AppState.swift) and Windows (app_state.rs, e2e_tour.rs) send. */
  const SWIFT_SETTINGS_SECTIONS = ["ai", "backup", "commands", "dictation", "general", "indicators", "labs", "meetings", "models", "privacy", "writing"];
  const WINDOWS_SETTINGS_SECTIONS = ["account", "ai", "commands", "dictation", "general", "indicators", "mcp", "meetings", "privacy", "speech-models"];

  it("finds every section Swift and Windows send in their source", () => {
    const swift = readFileSync(resolve(ROOT, "Sources/Resonant/App/AppNavigation.swift"), "utf8") + readFileSync(resolve(ROOT, "Sources/Resonant/App/AppState.swift"), "utf8");
    const sent = new Set([...swift.matchAll(/screen: "settings", section: "([a-z-]+)"/g)].map((m) => m[1]!));
    for (const sec of sent) expect(SWIFT_SETTINGS_SECTIONS).toContain(sec);
    const rust = ["Windows/src/app_state.rs", "Windows/src/e2e_tour.rs"].map((f) => readFileSync(resolve(ROOT, f), "utf8")).join("\n");
    const winSent = new Set([...rust.matchAll(/"screen": "settings", "section": "([a-z-]+)"/g)].map((m) => m[1]!));
    for (const sec of winSent) expect(WINDOWS_SETTINGS_SECTIONS).toContain(sec);
  });

  it.each([...new Set([...SWIFT_SETTINGS_SECTIONS, ...WINDOWS_SETTINGS_SECTIONS])])("settings/%s opens a rendered page", (section) => {
    const r = settingsRouteFromNav({ screen: "settings", section });
    expect(r).not.toBeNull();
    expect(r!.page).toBe(resolveSettingsRoute(section).page);
  });

  it("routes the vocabulary and ai-apps screens and Swift's anchors", () => {
    expect(settingsRouteFromNav({ screen: "vocabulary" })).toMatchObject({ page: "vocabulary" });
    expect(settingsRouteFromNav({ screen: "ai-apps" })).toMatchObject({ page: "ai", anchor: "sec-ai-apps" });
    expect(settingsRouteFromNav({ screen: "settings", section: "writing", anchor: "smart-links" })).toMatchObject({ page: "dictation", anchor: "smart-links" });
    expect(settingsRouteFromNav({ screen: "settings", section: "writing", anchor: "personalization" })).toMatchObject({ page: "dictation", anchor: "personalization" });
    expect(settingsRouteFromNav({ screen: "settings" })).toMatchObject({ page: "general" });
    expect(settingsRouteFromNav({ screen: "meetings" })).toBeNull();
  });

  it("sends nav.open through the same table in App.tsx", () => {
    const app = readFileSync(resolve(__dirname, "../App.tsx"), "utf8");
    expect(app).toMatch(/settingsRouteFromNav\(route\)/);
    expect(app).toMatch(/settingsRouteFromSearch\(location\.search\)/);
    expect(app).not.toMatch(/sec === "backup"/);
  });
});

describe("anchors Swift and the route table name exist on their pages", () => {
  const html = (page: SettingsPage) => renderToStaticMarkup(createElement(SettingsScreen, { page, onOpenImport: () => {} }));

  it.each([
    ["dictation", "smart-links"],
    ["dictation", "personalization"],
    ["dictation", "sec-writing-style"],
    ["dictation", "sec-memos"],
    ["dictation", "sec-languages"],
    ["privacy", "sec-telemetry"],
    ["privacy", "sec-local-http-api"],
    ["general", "sec-help"],
    ["general", "sec-diagnostic-report"],
    ["general", "sec-labs"],
    ["general", "sec-backup-import"],
    ["meetings", "sec-meeting-start"],
  ] as const)("%s renders #%s", (page, id) => {
    expect(html(page)).toContain(`id="${id}"`);
  });

  it("puts the Advanced-only anchors inside the page's collapsed Advanced", () => {
    for (const [page, id] of [["dictation", "smart-links"], ["dictation", "personalization"], ["privacy", "sec-telemetry"], ["privacy", "sec-local-http-api"], ["general", "sec-diagnostic-report"], ["general", "sec-labs"]] as const) {
      const out = html(page);
      expect(out.indexOf(`id="${id}"`)).toBeGreaterThan(out.indexOf('<details class="sl-adv"'));
    }
  });

  it("revealAnchor opens every <details> around the target before scrolling", () => {
    document.body.innerHTML = '<details id="outer"><summary>a</summary><details id="inner"><summary>b</summary><div id="target">x</div></details></details>';
    const target = document.getElementById("target")!;
    const scrolled = vi.fn();
    target.scrollIntoView = scrolled;
    expect(revealAnchor("target")).toBe(true);
    expect((document.getElementById("outer") as HTMLDetailsElement).open).toBe(true);
    expect((document.getElementById("inner") as HTMLDetailsElement).open).toBe(true);
    expect(scrolled).toHaveBeenCalled();
    expect(revealAnchor("missing")).toBe(false);
    document.body.innerHTML = "";
  });

  it("revealAnchor scrolls the nearest overflow container instead of calling scrollIntoView on the viewport", () => {
    document.body.innerHTML = '<div id="scroller" class="content" style="overflow-y: auto"><div id="target" style="scroll-margin-top: 16px">x</div></div>';
    const scroller = document.getElementById("scroller")!;
    const target = document.getElementById("target")!;
    const scrollTo = vi.fn();
    const scrollIntoView = vi.fn();
    scroller.scrollTop = 100;
    scroller.scrollTo = scrollTo;
    scroller.getBoundingClientRect = () => ({ top: 52, left: 0, right: 800, bottom: 752, width: 800, height: 700, x: 0, y: 52, toJSON: () => ({}) } as DOMRect);
    target.getBoundingClientRect = () => ({ top: 400, left: 0, right: 720, bottom: 782, width: 720, height: 382, x: 0, y: 400, toJSON: () => ({}) } as DOMRect);
    target.scrollIntoView = scrollIntoView;

    expect(revealAnchor("target")).toBe(true);
    expect(scrollTo).toHaveBeenCalledWith({ top: 432, behavior: "smooth" });
    expect(scrollIntoView).not.toHaveBeenCalled();
    document.body.innerHTML = "";
  });
});
