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
  settingsSidebarPages,
  SETTINGS_PAGES,
  SETTINGS_SECTIONS,
  SETTINGS_SIDEBAR,
} from "../settingsNav";
import {
  firstSettingsMatch,
  PresetSegmented,
  SettingsAdvanced,
  SettingsNavRow,
  SettingsPageHeader,
  SettingsRow,
  SettingsSection,
  SettingsSidebarNav,
  SettingsSubviewHeader,
} from "../components/SettingsLayout";
import { SettingsScreen } from "../screens/Settings";

// The shared Settings design system: six flat pages with search, a collapsed
// Advanced section per page, and section titles that sit above their cards.

const __dirname = dirname(fileURLToPath(import.meta.url));
const SRC = resolve(__dirname, "..");

describe("settings navigation", () => {
  it("has exactly six sidebar pages, flat and in order", () => {
    expect(SETTINGS_SIDEBAR).toEqual(["general", "dictation", "meetings", "indicators", "ai", "privacy"]);
    expect(settingsSidebarPages().map((p) => p.label)).toEqual(["General", "Dictation", "Meetings", "Indicator", "AI", "Privacy"]);
    expect(SETTINGS_PAGES.filter((p) => !p.hidden).map((p) => p.id)).toEqual([...SETTINGS_SIDEBAR]);
  });

  it("keeps Speech models and Vocabulary as Dictation subviews, not sidebar rows", () => {
    for (const id of ["speech-models", "vocabulary"] as const) {
      const meta = SETTINGS_PAGES.find((p) => p.id === id)!;
      expect(meta.hidden).toBe(true);
      expect(meta.parent).toBe("dictation");
    }
  });

  it("has no groups, overview or top bar any more", () => {
    const nav = readFileSync(resolve(SRC, "settingsNav.tsx"), "utf8");
    const layout = readFileSync(resolve(SRC, "components/SettingsLayout.tsx"), "utf8");
    expect(nav).not.toMatch(/SETTINGS_GROUPS/);
    expect(layout).not.toMatch(/function SettingsOverview|function SettingsTopBar/);
  });
});

describe("Search settings…", () => {
  it("returns the six pages for an empty query", () => {
    expect(searchSettings("  ").pages.map((p) => p.id)).toEqual([...SETTINGS_SIDEBAR]);
    expect(searchSettings("").sections).toEqual([]);
  });

  it("matches pages and sections, including Advanced ones, labelled as such", () => {
    const r = searchSettings("language");
    expect(r.pages.map((p) => p.id)).toContain("dictation");
    expect(r.sections.some((s) => s.page === "dictation" && s.anchor === "sec-languages" && !s.advanced)).toBe(true);
    expect(r.sections.some((s) => s.page === "speech-models" && s.pageLabel === "Dictation › Speech models")).toBe(true);

    const pause = searchSettings("pause media").sections.find((s) => s.label === "While recording");
    expect(pause).toMatchObject({ page: "meetings", advanced: true });
    expect(searchSettings("notes ask").pages.map((p) => p.id)).toContain("ai");
    expect(searchSettings("clear glass").sections.some((s) => s.page === "general" && s.anchor === "sec-labs" && s.advanced)).toBe(true);
    expect(searchSettings("extended telemetry").sections.some((s) => s.page === "privacy" && s.anchor === "sec-telemetry" && s.advanced)).toBe(true);
    expect(searchSettings("pin display").pages.map((p) => p.id)).toContain("indicators");
    expect(searchSettings("pin display").sections.some((s) => s.page === "indicators" && s.anchor === "sec-display" && !s.advanced)).toBe(true);
    expect(searchSettings("monitor").sections.some((s) => s.page === "indicators" && s.anchor === "sec-display" && !s.advanced)).toBe(true);
    for (const query of ["glass circle", "circle", "single dot"]) {
      const hits = searchSettings(query);
      expect(hits.pages.map((p) => p.id)).toContain("indicators");
      expect(hits.sections.some((s) => s.page === "indicators" && s.anchor === "sec-glass-form" && !s.advanced)).toBe(true);
    }
  });

  it("lists main-page matches before Advanced ones", () => {
    const hits = searchSettings("audio").sections;
    const firstAdvanced = hits.findIndex((h) => h.advanced);
    if (firstAdvanced >= 0) expect(hits.slice(firstAdvanced).every((h) => h.advanced)).toBe(true);
  });

  it("needs every word to match, and finds nothing for nonsense", () => {
    expect(searchSettings("microphone zzz").pages).toEqual([]);
    expect(searchSettings("qqqqq")).toEqual({ pages: [], sections: [] });
    expect(firstSettingsMatch("qqqqq")).toBeNull();
    expect(firstSettingsMatch("privacy")).toEqual({ page: "privacy", anchor: null });
    expect(firstSettingsMatch("smart links")).toEqual({ page: "dictation", anchor: "smart-links" });
    // A section named by the query beats a page that only lists it as a keyword.
    expect(firstSettingsMatch("telemetry")).toEqual({ page: "privacy", anchor: "sec-telemetry" });
    expect(firstSettingsMatch("diagnostic report")).toEqual({ page: "general", anchor: "sec-diagnostic-report" });
  });

  it("anchors every section with a stable id", () => {
    expect(sectionSlug("Input & Language")).toBe("input-language");
    expect(sectionSlug("Voice ID & speaker learning")).toBe("voice-id-speaker-learning");
    // Swift deep links name these exact ids; they must never change.
    const swiftAnchors = ["smart-links", "personalization", "sec-telemetry", "sec-local-http-api"];
    for (const a of swiftAnchors) expect(SETTINGS_SECTIONS.some((s) => s.anchor === a)).toBe(true);
    for (const s of SETTINGS_SECTIONS) if (s.anchor && !swiftAnchors.includes(s.anchor) && s.anchor !== "learned-terms") expect(s.anchor).toMatch(/^sec-[a-z0-9-]+$/);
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

  it("shows ← Dictation above a subview", () => {
    const html = renderToStaticMarkup(createElement(SettingsSubviewHeader, { parentLabel: "Dictation", onBack: () => {} }));
    expect(html).toContain("sl-back");
    expect(html).toContain("Dictation");
  });

  it("folds Advanced into one collapsed disclosure", () => {
    const html = renderToStaticMarkup(createElement(SettingsAdvanced, null, createElement("p", null, "inside")));
    expect(html).toMatch(/^<details class="sl-adv" id="sec-advanced">/);
    expect(html).not.toContain(" open");
    expect(html).toContain("Advanced");
    expect(html).toContain("inside");
  });

  it("shows a read-only Custom segment when stored values match no option", () => {
    const opts = [{ id: "a", label: "A" }, { id: "b", label: "B" }] as const;
    const custom = renderToStaticMarkup(createElement(PresetSegmented, { label: "X", value: "custom", options: opts, onChange: () => {} }));
    expect(custom).toContain("Custom");
    expect(custom).toContain('aria-disabled="true"');
    const plain = renderToStaticMarkup(createElement(PresetSegmented, { label: "X", value: "a", options: opts, onChange: () => {} }));
    expect(plain).not.toContain("Custom");
    expect(plain).toContain('aria-pressed="true"');
  });

  it("filters the sidebar and lists matching sections", () => {
    const all = renderToStaticMarkup(createElement(SettingsSidebarNav, { query: "", current: "dictation", onOpen: () => {} }));
    expect((all.match(/<button/g) ?? []).length).toBe(6);
    const html = renderToStaticMarkup(createElement(SettingsSidebarNav, { query: "microphone", current: "dictation", onOpen: () => {} }));
    expect(html).toContain("Dictation");
    expect(html).not.toContain(">Privacy<");
    expect(html).toContain("Sections");
    const adv = renderToStaticMarkup(createElement(SettingsSidebarNav, { query: "smart links", current: "dictation", onOpen: () => {} }));
    expect(adv).toContain("Dictation · Advanced");
    const empty = renderToStaticMarkup(createElement(SettingsSidebarNav, { query: "qqqqq", current: "general", onOpen: () => {} }));
    expect(empty).toContain("No settings match");
  });
});

describe("Notes & Ask engine placement", () => {
  it("no longer shows the AI status pill in the top bar", () => {
    const app = readFileSync(resolve(SRC, "App.tsx"), "utf8");
    expect(app).not.toMatch(/AIStatusPill/);
  });

  it("keeps Meetings to five rows, with everything else in Advanced", () => {
    const html = renderToStaticMarkup(createElement(SettingsScreen, { page: "meetings", onOpenImport: () => {} }));
    const adv = html.indexOf('class="sl-adv"');
    expect(adv).toBeGreaterThan(0);
    for (const t of ["Record meetings", ">Start<", "Default note template", "After a meeting"]) {
      expect(html.indexOf(t)).toBeGreaterThan(0);
      expect(html.indexOf(t)).toBeLessThan(adv);
    }
    for (const t of ["Smart meeting auto-stop", "Pause media while recording", "Voice ID", "Post-meeting webhooks", "Attendee profile photos"]) expect(html.indexOf(t)).toBeGreaterThan(adv);
    expect(html).not.toContain("Notes &amp; Ask engine");
  });

  it("orders Dictation's main rows and folds the rest into Advanced", () => {
    const html = renderToStaticMarkup(createElement(SettingsScreen, { page: "dictation", onOpenImport: () => {} }));
    const adv = html.indexOf('class="sl-adv"');
    const order = [">Trigger key<", "Activation mode", ">Microphone<", "Languages", "Speech model", "Writing style", "Vocabulary", "Memo shortcut", "Auto-press Enter"];
    const positions = order.map((t) => html.indexOf(t));
    expect(positions.every((p) => p >= 0 && p < adv)).toBe(true);
    expect([...positions].sort((a, b) => a - b)).toEqual(positions);
    for (const t of ["Backup trigger keys", "Paste delivery mode", "Duck system audio", "Low-latency capture", "Hot-word activation", "Copy to clipboard"]) expect(html.indexOf(t)).toBeGreaterThan(adv);
    // No more shortcuts table or circular links.
    expect(html).not.toContain("kbd-grid");
    expect(html).not.toContain("Open Labs");
    expect(html).not.toContain("Open Indicators");
    for (const id of ['id="sec-writing-style"', 'id="sec-memos"']) expect(html).toContain(id);
  });

  it("uses no sparkle or star glyphs in the new Settings files", () => {
    for (const f of [
      "components/SettingsLayout.tsx", "components/LanguagePriming.tsx", "settingsNav.tsx", "settings-layout.css", "mergedControls.ts",
      "screens/settings/Dictation.tsx", "screens/settings/Meetings.tsx", "screens/settings/General.tsx", "screens/settings/shared.tsx",
      "screens/settings/LegacyOverlayControls.tsx", "screens/Privacy.tsx", "screens/Labs.tsx", "screens/AIProcessing.tsx", "screens/Writing.tsx",
    ]) {
      const src = readFileSync(resolve(SRC, f), "utf8");
      expect(src).not.toMatch(/[✨★✦⭐]|sparkle|Icons\.star/i);
    }
  });

  it("contains scroll regions within the window shell and fits the Indicator wing bar", () => {
    const stylesCss = readFileSync(resolve(SRC, "styles.css"), "utf8");
    expect(stylesCss).toMatch(/html,\s*body\s*\{[^}]*overflow:\s*clip;/);
    expect(stylesCss).toMatch(/\.win\s*\{[^}]*grid-template-rows:\s*minmax\(0,\s*1fr\);[^}]*overflow:\s*clip;/);
    expect(stylesCss).toMatch(/\.content\s*\{[^}]*position:\s*relative;/);
    expect(stylesCss).toMatch(/\.main-body\s*\{[^}]*overflow:\s*clip;/);

    const layoutCss = readFileSync(resolve(SRC, "settings-layout.css"), "utf8");
    expect(layoutCss).toContain(".mu-gallery { gap: 0; }");
    expect(layoutCss).toContain(".mu-gallery > .mu-wings { justify-self: start; }");
    expect(layoutCss).not.toContain(".mu-stage > .mu-wings");

    const museumCss = readFileSync(resolve(SRC, "screens/indicator-museum.css"), "utf8");
    expect(museumCss).toMatch(/\.mu-wings\s*\{[^}]*width:\s*fit-content;/);
  });
});
