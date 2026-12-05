import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

vi.mock("../bridge", async () => {
  const actual = await vi.importActual<typeof import("../bridge")>("../bridge");
  return { ...actual, call: vi.fn().mockResolvedValue({}), on: vi.fn().mockReturnValue(() => {}) };
});

import {
  isSlashShortcut,
  searchSettings,
  sectionSlug,
  settingsNavGroups,
  SETTINGS_PAGES,
  SETTINGS_SECTIONS,
} from "../settingsNav";
import {
  firstSettingsMatch,
  SettingsNavRow,
  SettingsOverview,
  SettingsPageHeader,
  SettingsRow,
  SettingsSection,
  SettingsSidebarNav,
  SettingsTopBar,
} from "../components/SettingsLayout";
import { SettingsScreen } from "../screens/Settings";

// The shared Settings design system: overview, grouped sidebar with search,
// breadcrumbs, and section titles that sit above their cards.

const __dirname = dirname(fileURLToPath(import.meta.url));
const SRC = resolve(__dirname, "..");
const visible = SETTINGS_PAGES.filter((p) => !p.hidden);

describe("settings navigation groups", () => {
  it("lists every visible page exactly once, in sidebar order", () => {
    const flat = settingsNavGroups().flatMap((g) => g.pages.map((p) => p.id));
    expect(flat).toEqual(visible.map((p) => p.id));
    expect(visible.every((p) => p.group && p.blurb)).toBe(true);
  });

  it("keeps the overview a hidden page so the sidebar order stays the same", () => {
    const overview = SETTINGS_PAGES.find((p) => p.id === "overview");
    expect(overview?.hidden).toBe(true);
  });
});

describe("Search settings…", () => {
  it("returns every visible page for an empty query", () => {
    expect(searchSettings("  ").pages.map((p) => p.id)).toEqual(visible.map((p) => p.id));
    expect(searchSettings("").sections).toEqual([]);
  });

  it("matches pages by name, line and keywords, and sections inside them", () => {
    const r = searchSettings("language");
    expect(r.pages.map((p) => p.id)).toContain("dictation");
    expect(r.pages.map((p) => p.id)).toContain("speech-models");
    expect(r.sections.some((s) => s.page === "dictation" && s.anchor === "sec-languages")).toBe(true);
    expect(searchSettings("pause media").sections.map((s) => s.label)).toContain("While recording");
    expect(searchSettings("notes ask").pages.map((p) => p.id)).toContain("ai");
  });

  it("needs every word to match, and finds nothing for nonsense", () => {
    expect(searchSettings("microphone zzz").pages).toEqual([]);
    expect(searchSettings("qqqqq")).toEqual({ pages: [], sections: [] });
    expect(firstSettingsMatch("qqqqq")).toBeNull();
    expect(firstSettingsMatch("privacy")).toEqual({ page: "privacy", anchor: null });
  });

  it("anchors every section with the same slug SettingsSection uses", () => {
    expect(sectionSlug("Input & Language")).toBe("input-language");
    expect(sectionSlug("Voice ID & speaker learning")).toBe("voice-id-speaker-learning");
    for (const s of SETTINGS_SECTIONS) if (s.anchor) expect(s.anchor).toMatch(/^sec-[a-z0-9-]+$/);
  });

  it("focuses with / only outside text fields and without modifiers", () => {
    const key = (k: string, mods: Partial<KeyboardEvent> = {}) => ({ key: k, metaKey: false, ctrlKey: false, altKey: false, ...mods });
    const input = document.createElement("input");
    const div = document.createElement("div");
    document.body.append(input, div);
    expect(isSlashShortcut(key("/"), div)).toBe(true);
    expect(isSlashShortcut(key("/"), document.body)).toBe(true);
    expect(isSlashShortcut(key("/"), input)).toBe(false);
    expect(isSlashShortcut(key("/", { metaKey: true }), div)).toBe(false);
    expect(isSlashShortcut(key("k"), div)).toBe(false);
    input.remove();
    div.remove();
  });
});

describe("Settings layout primitives", () => {
  it("puts a section's title and line above its bordered card", () => {
    const html = renderToStaticMarkup(
      createElement(SettingsSection, { title: "Input & Language", description: "One line" },
        createElement(SettingsRow, { title: "Microphone", description: "Used for dictation" }, createElement("button", null, "Test"))),
    );
    expect(html).toContain('id="sec-input-language"');
    expect(html.indexOf("sl-sec-title")).toBeLessThan(html.indexOf("set-card sl-card"));
    expect(html.indexOf("sl-sec-sub")).toBeLessThan(html.indexOf("set-card sl-card"));
    expect(html).toContain('class="set sl-row"');
  });

  it("renders nav rows with an icon badge and a chevron", () => {
    const html = renderToStaticMarkup(createElement(SettingsNavRow, { title: "Dictation", description: "Trigger key", icon: createElement("i"), onClick: () => {} }));
    expect(html).toContain("sl-nav-row");
    expect(html).toContain("sl-ic");
    expect(html).toContain("sl-chev");
  });

  it("renders a 22px page title with a line and an action slot", () => {
    const html = renderToStaticMarkup(createElement(SettingsPageHeader, { title: "Dictation", sub: "Trigger key", actions: createElement("button", null, "Do") }));
    expect(html).toContain("<h1>Dictation</h1>");
    expect(html).toContain("scr-sub");
    expect(html).toContain("sl-head-actions");
  });

  it("shows Settings / Page and Back to settings, and only Settings on the overview", () => {
    const page = renderToStaticMarkup(createElement(SettingsTopBar, { page: "vocabulary", onOverview: () => {} }));
    expect(page).toContain(">Settings</button>");
    expect(page).toContain("Dictation");
    expect(page).toContain("Vocabulary");
    expect(page).toContain("Back to settings");
    const overview = renderToStaticMarkup(createElement(SettingsTopBar, { page: "overview", onOverview: () => {} }));
    expect(overview).toContain("Settings");
    expect(overview).not.toContain("Back to settings");
  });

  it("lists every visible page on the overview, grouped", () => {
    const html = renderToStaticMarkup(createElement(SettingsOverview, { onOpen: () => {} }));
    expect((html.match(/class="sl-nav-row"/g) ?? []).length).toBe(visible.length);
    for (const g of settingsNavGroups()) expect(html).toContain(g.label.replace("&", "&amp;"));
    for (const p of visible) expect(html).toContain(p.label.replace("&", "&amp;"));
  });

  it("filters the sidebar and lists matching sections", () => {
    const html = renderToStaticMarkup(createElement(SettingsSidebarNav, { query: "microphone", current: "dictation", onOpen: () => {} }));
    expect(html).toContain("Dictation");
    expect(html).not.toContain(">Privacy<");
    expect(html).toContain("Sections");
    const empty = renderToStaticMarkup(createElement(SettingsSidebarNav, { query: "qqqqq", current: "general", onOpen: () => {} }));
    expect(empty).toContain("No settings match");
  });
});

describe("Notes & Ask engine placement", () => {
  it("no longer shows the AI status pill in the top bar", () => {
    const app = readFileSync(resolve(SRC, "App.tsx"), "utf8");
    expect(app).not.toMatch(/AIStatusPill/);
  });

  it("presents the Notes & Ask engine at the top of Settings › Meetings", () => {
    const html = renderToStaticMarkup(createElement(SettingsScreen, { page: "meetings", onOpenImport: () => {} }));
    expect(html).toContain("Notes &amp; Ask engine");
    expect(html.indexOf("Notes &amp; Ask engine")).toBeLessThan(html.indexOf("Calendar &amp; detection"));
  });

  it("groups Dictation into titled sections with Languages near the top", () => {
    const html = renderToStaticMarkup(createElement(SettingsScreen, { page: "dictation", onOpenImport: () => {} }));
    const order = ["Trigger key", "Languages", ">Microphone<", "Indicator &amp; live preview", "Output &amp; delivery", ">Audio<", ">Shortcuts<"];
    const positions = order.map((t) => html.indexOf(t));
    expect(positions.every((p) => p >= 0)).toBe(true);
    expect([...positions].sort((a, b) => a - b)).toEqual(positions);
  });

  it("uses no sparkle or star glyphs in the new Settings files", () => {
    for (const f of ["components/SettingsLayout.tsx", "components/LanguagePriming.tsx", "settingsNav.tsx", "settings-layout.css"]) {
      const src = readFileSync(resolve(SRC, f), "utf8");
      expect(src).not.toMatch(/[✨★✦⭐]|sparkle|Icons\.star/i);
    }
  });
});
