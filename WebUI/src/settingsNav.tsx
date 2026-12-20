import type { ReactNode } from "react";
import { Icons } from "./components/Icons";

// Settings information architecture: six flat pages, two subviews opened from
// Dictation, the table that sends every older page id somewhere sensible, and
// the search index behind "Search settings…". Pure data and functions (no
// screens), so App.tsx, the Settings screens and the tests all read one source.

/** Every id a link, a push (`nav.open`) or `?settings=` may name. The first
 *  eight render; the rest are older pages kept so their links still land. */
export type SettingsPage =
  | "overview"
  | "general"
  | "labs"
  | "dictation"
  | "speech-models"
  | "memos"
  | "writing"
  | "meetings"
  | "indicators"
  | "commands"
  | "privacy"
  | "ai"
  | "vocabulary"
  | "mcp"
  | "account"
  | "diagnostics";

/** What Settings actually renders: the six sidebar pages and Dictation's two subviews. */
export type SettingsView = "dictation" | "meetings" | "indicators" | "ai" | "privacy" | "general" | "speech-models" | "vocabulary";

export const SETTINGS_SIDEBAR: readonly SettingsView[] = ["general", "dictation", "meetings", "indicators", "ai", "privacy"];
export const SETTINGS_SUBVIEWS: readonly SettingsView[] = ["speech-models", "vocabulary"];

export interface SettingsPageMeta {
  id: SettingsPage;
  label: string;
  title: string;
  sub?: string;
  /** Extra words "Search settings…" matches. */
  keywords?: string;
  icon: () => ReactNode;
  /** Not a sidebar row: a subview or an older id that routes elsewhere. */
  hidden?: boolean;
  /** Subviews open from this page and show a "← Parent" header. */
  parent?: SettingsView;
}

/** The six sidebar pages in order, then the subviews, then older ids. */
export const SETTINGS_PAGES: SettingsPageMeta[] = [
  {
    id: "general", label: "General", title: "General",
    sub: "Updates, startup, sounds, help and backups.",
    keywords: "updates beta dock taskbar login startup sounds volume help support community discord backup import export diagnostics labs check setup",
    icon: () => <Icons.gear />,
  },
  {
    id: "dictation", label: "Dictation", title: "Dictation",
    sub: "Your trigger key, microphone, languages and how words are written.",
    keywords: "hotkey trigger fn key hold toggle microphone mic language primed german english paste clipboard enter writing style vocabulary memo shortcut speech model",
    icon: () => <Icons.dictation />,
  },
  {
    id: "meetings", label: "Meetings", title: "Meetings",
    sub: "When meetings record, the notes they get, and what happens after.",
    keywords: "calendar detect record transcription voice id speaker webhook notes templates ask apple notes pause media iphone sync screen context screen share slides ocr visual capture",
    icon: () => <Icons.meeting />,
  },
  {
    id: "indicators", label: "Indicator", title: "Indicator",
    keywords: "indicator notch pill orb caret dot bezel menu bar sliver chamfer pip screen edge look live preview words display monitor pin follow glass circle single dot floating circle shape",
    icon: () => <Icons.indicator />,
  },
  {
    id: "ai", label: "AI", title: "AI",
    keywords: "ai processing notes ask engine model apple intelligence ollama lm studio local byok api key claude codex gemini cli cleanup mcp apps chatgpt cursor voice commands agent webhook",
    icon: () => <Icons.cpu />,
  },
  {
    id: "privacy", label: "Privacy", title: "Privacy",
    sub: "What Resonant keeps, what it reads, and what it shares.",
    keywords: "privacy retention storage audio recordings excluded apps context telemetry analytics crash hipaa http api delete erase",
    icon: () => <Icons.shield />,
  },
  // Subviews, opened from Dictation.
  { id: "speech-models", label: "Speech models", title: "Speech Models", hidden: true, parent: "dictation", icon: () => <Icons.speech />,
    keywords: "models parakeet nemotron qwen cohere language recommend download transcription offline" },
  { id: "vocabulary", label: "Vocabulary", title: "Vocabulary", hidden: true, parent: "dictation", icon: () => <Icons.words />,
    keywords: "words dictionary spelling names learned terms" },
  // Older ids: kept so links, pushes and ?settings= still land (see LEGACY_SETTINGS_ROUTES).
  { id: "overview", label: "Settings", title: "Settings", hidden: true, icon: () => <Icons.gear /> },
  { id: "writing", label: "Writing", title: "Dictation", hidden: true, icon: () => <Icons.pen /> },
  { id: "memos", label: "Memos", title: "Dictation", hidden: true, icon: () => <Icons.memo /> },
  { id: "commands", label: "Voice commands", title: "AI", hidden: true, icon: () => <Icons.command /> },
  { id: "mcp", label: "AI apps", title: "AI", hidden: true, icon: () => <Icons.mcpLogo /> },
  { id: "account", label: "Help", title: "General", hidden: true, icon: () => <Icons.support /> },
  { id: "diagnostics", label: "Diagnostic report", title: "General", hidden: true, icon: () => <Icons.pulse /> },
  { id: "labs", label: "Labs", title: "General", hidden: true, icon: () => <Icons.labs /> },
];

export const isSettingsPage = (v: string | null | undefined): v is SettingsPage => SETTINGS_PAGES.some((p) => p.id === v);
export const isSettingsView = (v: string | null | undefined): v is SettingsView =>
  SETTINGS_SIDEBAR.includes(v as SettingsView) || SETTINGS_SUBVIEWS.includes(v as SettingsView);

/** True while voice commands are hidden until they're ready: AI drops its Voice commands section. */
export const COMMANDS_HIDDEN: boolean = false;

// ── routing ────────────────────────────────────────────────────────────────

export interface SettingsRoute {
  page: SettingsView;
  /** Element id to reveal once the page renders. */
  anchor?: string;
  /** The anchor sits inside the page's collapsed Advanced section. */
  openAdvanced?: boolean;
}

/** Every older page id (and the section names Swift and older links send) → where it lives now.
 *  `?settings=`, `nav.open` and `openSettings` all go through this one table. */
export const LEGACY_SETTINGS_ROUTES: Readonly<Record<string, SettingsRoute>> = {
  overview: { page: "general" },
  writing: { page: "dictation", anchor: "sec-writing-style" },
  memos: { page: "dictation", anchor: "sec-memos" },
  commands: { page: "ai", anchor: "sec-voice-commands" },
  mcp: { page: "ai", anchor: "sec-ai-apps" },
  "ai-apps": { page: "ai", anchor: "sec-ai-apps" },
  account: { page: "general", anchor: "sec-help" },
  support: { page: "general", anchor: "sec-help" },
  backup: { page: "general", anchor: "sec-help" },
  diagnostics: { page: "general", anchor: "sec-diagnostic-report", openAdvanced: true },
  labs: { page: "general", anchor: "sec-labs", openAdvanced: true },
  models: { page: "speech-models" },
  speech: { page: "speech-models" },
  dictionary: { page: "vocabulary" },
  indicator: { page: "indicators" },
  "dictation-indicator": { page: "indicators" },
  "meeting-indicator": { page: "indicators" },
};

/** Older in-page anchors that moved with their page (e.g. `#diagnostics` on Support). */
const LEGACY_ANCHORS: Readonly<Record<string, string>> = {
  diagnostics: "sec-diagnostic-report",
};

/** Where a page id (current or older) and an optional anchor land. An explicit
 *  anchor wins over the table's; unknown ids open General. */
export function resolveSettingsRoute(id: string | null | undefined, anchor?: string | null): Required<Omit<SettingsRoute, "anchor">> & { anchor: string | null } {
  const key = (id ?? "").trim();
  const named = anchor?.trim() || null;
  const fixed = named ? (LEGACY_ANCHORS[named] ?? named) : null;
  if (isSettingsView(key)) return { page: key, anchor: fixed, openAdvanced: false };
  const legacy = LEGACY_SETTINGS_ROUTES[key];
  if (legacy) return { page: legacy.page, anchor: fixed ?? legacy.anchor ?? null, openAdvanced: Boolean(legacy.openAdvanced) && !fixed };
  return { page: "general", anchor: fixed, openAdvanced: false };
}

export type ResolvedSettingsRoute = ReturnType<typeof resolveSettingsRoute>;

/** `?settings=<id>` (or the older `?vocabulary` / `?mcp`), with an optional `&anchor=`. Null when the URL names no Settings page. */
export function settingsRouteFromSearch(search: string): ResolvedSettingsRoute | null {
  const p = new URLSearchParams(search);
  const id = p.has("vocabulary") ? "vocabulary" : p.has("mcp") ? "mcp" : p.has("settings") ? p.get("settings") : null;
  if (id === null) return null;
  return resolveSettingsRoute(id, p.get("anchor"));
}

/** A `nav.open` push from Swift or Windows, when it names a Settings destination. */
export function settingsRouteFromNav(route: { screen: string; section?: string | null; anchor?: string | null }): ResolvedSettingsRoute | null {
  if (route.screen === "vocabulary" || route.screen === "ai-apps") return resolveSettingsRoute(route.screen, route.anchor);
  if (route.screen === "settings") return resolveSettingsRoute(route.section ?? "general", route.anchor);
  return null;
}

/** The sidebar row a view belongs to (subviews highlight Dictation). */
export function sidebarPageFor(page: SettingsPage | SettingsView): SettingsView {
  const r = resolveSettingsRoute(page);
  const meta = SETTINGS_PAGES.find((p) => p.id === r.page);
  return meta?.parent ?? r.page;
}

export const settingsPageMeta = (page: SettingsPage | SettingsView): SettingsPageMeta =>
  SETTINGS_PAGES.find((p) => p.id === resolveSettingsRoute(page).page) ?? SETTINGS_PAGES[0]!;

/** The six sidebar rows, in order. */
export const settingsSidebarPages = (): SettingsPageMeta[] =>
  SETTINGS_SIDEBAR.map((id) => SETTINGS_PAGES.find((p) => p.id === id)!);

// ── search ─────────────────────────────────────────────────────────────────

/** A section inside a page, so "Search settings…" can land on it. */
export interface SettingsSectionEntry {
  page: SettingsView;
  label: string;
  /** The element id to reveal. */
  anchor?: string;
  keywords?: string;
  /** Lives in the page's collapsed Advanced section. */
  advanced?: boolean;
}

/** "Input & Language" → "input-language". SettingsSection ids use it, so anchors stay in sync. */
export const sectionSlug = (title: string) =>
  title.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");

const sec = (page: SettingsView, label: string, keywords = "", anchor = `sec-${sectionSlug(label)}`): SettingsSectionEntry => ({
  page, label, anchor, keywords,
});
const adv = (page: SettingsView, label: string, keywords = "", anchor = `sec-${sectionSlug(label)}`): SettingsSectionEntry => ({
  ...sec(page, label, keywords, anchor), advanced: true,
});

export const SETTINGS_SECTIONS: SettingsSectionEntry[] = [
  // Dictation
  sec("dictation", "Trigger key", "hotkey fn globe hold toggle hands-free"),
  sec("dictation", "Microphone", "mic input device test"),
  sec("dictation", "Languages", "language primed german english auto-detect switch next dictation"),
  sec("dictation", "Speech model", "model parakeet download"),
  sec("dictation", "Writing style", "verbatim clean polish polished tone cleanup"),
  sec("dictation", "Vocabulary", "words dictionary spelling names learned terms"),
  sec("dictation", "Memo shortcut", "memo voice note control chord", "sec-memos"),
  sec("dictation", "Auto-press Enter", "enter submit send auto"),
  adv("dictation", "Backup trigger keys", "alternate keys hotkey hands-free spacebar double tap lock", "sec-trigger-options"),
  adv("dictation", "Delivery", "paste clipboard direct typing accessibility copy"),
  adv("dictation", "Audio", "duck system audio low latency hot word wake phrase"),
  adv("dictation", "Memo live preview", "memo live text streaming", "sec-memo-preview"),
  adv("dictation", "Text cleanup", "punctuation filler false starts numbers bullet points finishing speed rewrite highlighted"),
  adv("dictation", "Email sign-off", "email footer signature sign-off name", "sec-email-footer"),
  adv("dictation", "Smart links", "smart links url trigger phrase", "smart-links"),
  adv("dictation", "Writing style rules", "personalization per app site surface formatting lowercase sentence case trailing period bullets ai note slack discord gmail", "personalization"),
  // Speech models and Vocabulary (subviews)
  sec("speech-models", "Language & models", "language primed recommend best fit", "sec-your-setup"),
  sec("speech-models", "Dictation models", "download parakeet nemotron qwen"),
  sec("speech-models", "Meeting models", "meeting transcription download"),
  sec("vocabulary", "Learned terms", "personalization dictionary learned suppress restore", "learned-terms"),
  // Meetings
  sec("meetings", "Record meetings", "enable meeting recording detect"),
  sec("meetings", "Start", "auto start ask join prompt calendar hints auto stop", "sec-meeting-start"),
  sec("meetings", "Calendar", "calendar google icloud exchange connect"),
  sec("meetings", "Default note template", "template notes manage", "sec-note-template"),
  sec("meetings", "After a meeting", "open notes when ready floating notes"),
  adv("meetings", "While recording", "pause media fixed microphone floating notes live notes open recording notes meeting starts smart meeting auto-stop"),
  adv("meetings", "Summaries", "summary detail summarization ai notes"),
  adv("meetings", "People", "your emails attendee profile photos gravatar"),
  adv("meetings", "Ask templates", "ask recipes templates"),
  adv("meetings", "Voice ID & speaker learning", "voice id speaker enroll voiceprints"),
  adv("meetings", "Post-meeting webhooks", "webhook url secret deliveries"),
  adv("meetings", "Apple Notes backup", "apple notes sync backup"),
  adv("meetings", "iPhone sync (offline)", "iphone sync pair offline local"),
  // Indicator
  sec("indicators", "Glass shape", "glass pill glass circle single dot floating circle capsule shape hide idle pin reset", "sec-glass-form"),
  sec("indicators", "Show words as you speak", "live preview words indicator", "sec-live-preview"),
  sec("indicators", "Display", "display screen monitor pin follow active external multi-monitor"),
  // AI
  sec("ai", "Active engine", "notes ask meetings engine who handles mode auto test connection", "sec-notes-ask-engine"),
  sec("ai", "Clean up dictations with AI", "cleanup ai dictation", "sec-ai-cleanup"),
  sec("ai", "Connect an engine", "apple intelligence subscription cli local ai ollama lm studio api key byok"),
  sec("ai", "Connect AI apps", "mcp model context protocol claude chatgpt cursor connect apps tailscale local network lan api key remote", "sec-ai-apps"),
  sec("ai", "Voice commands", "voice commands agent bot default target", "sec-voice-commands"),
  adv("ai", "Subscription CLI options", "preferred cli auto mode claude codex gemini", "sec-cli-options"),
  adv("ai", "Custom base URL", "custom openai compatible base url endpoint", "sec-custom-base-url"),
  adv("ai", "Command webhooks", "webhook grokbot openclaw hermes connect", "sec-command-webhooks"),
  adv("ai", "Folder rules & test run", "folder rules workspace test run command", "sec-command-more"),
  // Privacy
  sec("privacy", "History retention", "retention delete days storage", "sec-your-data"),
  sec("privacy", "Keep audio recordings", "save audio recordings meetings memos dictations", "sec-keep-audio"),
  sec("privacy", "Help improve Resonant", "analytics crash reports diagnostics usage", "sec-sharing"),
  sec("privacy", "HIPAA mode", "hipaa health compliance", "sec-hipaa"),
  sec("privacy", "Clear local data", "erase delete workspace danger", "sec-danger-zone"),
  adv("privacy", "Workspace folders", "workspace archive folder finder explorer"),
  adv("privacy", "Context capture", "context excluded apps ambient"),
  adv("privacy", "Telemetry", "extended telemetry labs analytics", "sec-telemetry"),
  adv("privacy", "Local HTTP API", "api token port curl"),
  // General
  sec("general", "Updates", "update version restart check"),
  sec("general", "Help", "help support contact email bug feature community discord", "sec-help"),
  sec("general", "Check my setup", "mic test paste test microphone"),
  sec("general", "Back up & import", "backup export import granola otter", "sec-backup-import"),
  adv("general", "Beta updates", "beta builds"),
  adv("general", "Sound volume", "sounds volume chime"),
  adv("general", "Sidebar shortcuts", "sidebar shortcuts home dictations meetings memos", "sec-sidebar"),
  adv("general", "Welcome guide", "welcome guide setup onboarding replay"),
  adv("general", "Diagnostic report", "diagnostics logs report export", "sec-diagnostic-report"),
  adv("general", "Labs", "labs beta experimental feature flags additional indicators clear glass pill glass circle single dot live field streaming type live meeting tags smart meeting auto-stop", "sec-labs"),
];

export interface SettingsSearchHit extends SettingsSectionEntry {
  /** The page it lives on ("Dictation", or "Dictation › Speech models" for a subview). */
  pageLabel: string;
}

export interface SettingsSearchResult {
  /** Sidebar pages whose name, line or keywords match. */
  pages: SettingsPageMeta[];
  /** Sections inside pages (including Advanced ones) that match, for jumping straight there. */
  sections: SettingsSearchHit[];
}

const words = (q: string) => q.toLowerCase().split(/\s+/).filter(Boolean);
const haystack = (...parts: (string | undefined)[]) => parts.filter(Boolean).join(" ").toLowerCase();
const matchesAll = (text: string, terms: string[]) => terms.every((t) => text.includes(t));

const pageLabelFor = (page: SettingsView) => {
  const meta = SETTINGS_PAGES.find((p) => p.id === page)!;
  return meta.parent ? `${SETTINGS_PAGES.find((p) => p.id === meta.parent)!.label} › ${meta.label}` : meta.label;
};

/** "Search settings…": every term must appear in a page's (or section's) name, line or keywords. */
export function searchSettings(query: string): SettingsSearchResult {
  const terms = words(query);
  const visible = settingsSidebarPages();
  if (terms.length === 0) return { pages: visible, sections: [] };
  const pages = visible.filter((p) => matchesAll(haystack(p.label, p.title, p.sub, p.keywords), terms));
  const byName = (label: string) => (matchesAll(haystack(label), terms) ? 0 : 1);
  const sections = SETTINGS_SECTIONS
    .filter((s) => matchesAll(haystack(s.label, s.keywords), terms))
    // Sections named by the query first, then main-page matches before Advanced
    // ones (labelled as such).
    .sort((a, b) => byName(a.label) - byName(b.label) || Number(Boolean(a.advanced)) - Number(Boolean(b.advanced)))
    .map((s) => ({ ...s, pageLabel: pageLabelFor(s.page) }))
    .slice(0, 10);
  return { pages, sections };
}

/** First match for Enter in the search field: a page named by the query, else a
 *  section named by it (opening Advanced if that's where it lives), else the best
 *  keyword match. "telemetry" opens Privacy › Telemetry, not just Privacy. */
export function firstSettingsMatch(query: string): { page: SettingsView; anchor: string | null } | null {
  const terms = words(query);
  const r = searchSettings(query);
  const named = (...text: (string | undefined)[]) => matchesAll(haystack(...text), terms);
  const page = r.pages.find((p) => named(p.label, p.title));
  if (page) return { page: page.id as SettingsView, anchor: null };
  const section = r.sections.find((s) => named(s.label));
  if (section) return { page: section.page, anchor: section.anchor ?? null };
  if (r.pages[0]) return { page: r.pages[0].id as SettingsView, anchor: null };
  if (r.sections[0]) return { page: r.sections[0].page, anchor: r.sections[0].anchor ?? null };
  return null;
}

/** True when a key press should focus "Search settings…": "/" outside any text field or menu. */
export function isSlashShortcut(e: Pick<KeyboardEvent, "key" | "metaKey" | "ctrlKey" | "altKey">, target: EventTarget | null): boolean {
  if (e.key !== "/" || e.metaKey || e.ctrlKey || e.altKey) return false;
  const el = target as HTMLElement | null;
  if (!el || typeof el.closest !== "function") return true;
  if (el.isContentEditable) return false;
  return !el.closest("input, textarea, select, [contenteditable=''], [contenteditable='true'], [role='textbox'], [role='combobox'], [role='menu'], [role='dialog']");
}

// ── reveal ─────────────────────────────────────────────────────────────────

function findScrollContainer(el: HTMLElement): HTMLElement | null {
  for (let p = el.parentElement; p && p !== document.body && p !== document.documentElement; p = p.parentElement) {
    const overflowY = getComputedStyle(p).overflowY;
    if ((overflowY === "auto" || overflowY === "scroll" || overflowY === "overlay") && typeof p.scrollTo === "function") {
      return p;
    }
  }
  return null;
}

/** Scroll to an element by id, first opening every collapsed `<details>` around it
 *  (Advanced sections, disclosures). Returns false while it isn't rendered yet. */
export function revealAnchor(id: string, { behavior = "smooth" }: { behavior?: ScrollBehavior } = {}): boolean {
  if (typeof document === "undefined") return false;
  const el = document.getElementById(id);
  if (!el) return false;
  for (let p: HTMLElement | null = el; p; p = p.parentElement) {
    if (p.tagName === "DETAILS" && !(p as HTMLDetailsElement).open) (p as HTMLDetailsElement).open = true;
  }
  const scroller = findScrollContainer(el);
  if (scroller) {
    const marginTop = parseFloat(getComputedStyle(el).scrollMarginTop) || 0;
    const top = scroller.scrollTop + (el.getBoundingClientRect().top - scroller.getBoundingClientRect().top) - marginTop;
    scroller.scrollTo({ top: Math.max(0, top), behavior });
  } else {
    el.scrollIntoView?.({ behavior, block: "start" });
  }
  return true;
}
