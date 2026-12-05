import type { ReactNode } from "react";
import { Icons } from "./components/Icons";
import { byPlatform } from "./platform";

// Settings information architecture: every page, the groups the sidebar and the
// overview list them under, and the search index behind "Search settings…".
// Pure data and functions (no screens), so App.tsx, the Settings screens and the
// tests all read one source. Settings.tsx re-exports the page list.

export type SettingsPage =
  | "overview"
  | "general"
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

export type SettingsGroupId = "app" | "capture" | "ai" | "data";

export const SETTINGS_GROUPS: { id: SettingsGroupId; label: string; sub: string }[] = [
  { id: "app", label: "App", sub: "How Resonant starts, updates and looks" },
  { id: "capture", label: "Capture", sub: "Dictation, memos, meetings and the models behind them" },
  { id: "ai", label: "AI", sub: "Voice commands, notes, Ask and connected AI apps" },
  { id: "data", label: "Data & support", sub: "Privacy, backups and getting help" },
];

export interface SettingsPageMeta {
  id: SettingsPage;
  label: string;
  title: string;
  sub?: string;
  /** One line on the overview card. */
  blurb?: string;
  group?: SettingsGroupId;
  /** Extra words "Search settings…" matches. */
  keywords?: string;
  icon: () => ReactNode;
  hidden?: boolean;
}

/** Every Settings page, in the order the sidebar lists them. The sidebar
 *  (App.tsx) owns navigation; AI & Notes, Speech Models, Commands, Indicators
 *  and AI apps render their own screens. */
export const SETTINGS_PAGES: SettingsPageMeta[] = [
  {
    id: "general", label: "General", title: "General", group: "app",
    get sub() { return byPlatform("Updates, appearance, notch overlay, and feedback sounds.", "Updates, appearance, top overlay, and feedback sounds."); },
    blurb: "Updates, startup, sidebar, overlay and sounds",
    keywords: "updates beta dock taskbar login startup sidebar notch overlay sounds volume appearance theme welcome",
    icon: () => <Icons.gear />,
  },
  {
    id: "dictation", label: "Dictation", title: "Dictation", group: "capture",
    sub: "Trigger key, language, microphone, delivery, writing style and vocabulary.",
    blurb: "Trigger key, languages, microphone and delivery",
    keywords: "hotkey trigger fn key hold toggle microphone mic language primed german english paste clipboard duck audio wake phrase writing vocabulary",
    icon: () => <Icons.dictation />,
  },
  {
    id: "speech-models", label: "Speech Models", title: "Speech Models", group: "capture",
    blurb: "Local models for dictation and meeting transcripts",
    keywords: "models parakeet nemotron qwen cohere language recommend download transcription offline",
    icon: () => <Icons.speech />,
  },
  {
    id: "memos", label: "Memos", title: "Memos", group: "capture",
    sub: "Quick voice notes from any app.",
    blurb: "Quick voice notes from any app",
    keywords: "memo voice note shortcut control live streaming save audio",
    icon: () => <Icons.memo />,
  },
  {
    id: "meetings", label: "Meetings", title: "Meetings", group: "capture",
    sub: "Calendar, detection, transcription, voice ID, webhooks and notes.",
    blurb: "Calendar, detection, transcripts, notes and Ask",
    keywords: "calendar detect record transcription voice id speaker webhook notes templates ask apple notes pause media",
    icon: () => <Icons.meeting />,
  },
  {
    id: "indicators", label: "Indicators", title: "Indicators", group: "capture",
    blurb: "How Resonant shows it’s listening",
    keywords: "indicator notch pill orb caret dot bezel menu bar sliver chamfer pip screen edge look",
    icon: () => <Icons.indicator />,
  },
  {
    id: "commands", label: "Commands", title: "Commands", group: "ai",
    blurb: "Voice commands routed to your AI coding tools",
    keywords: "voice commands agent bot webhook claude code cursor codex folder routing",
    icon: () => <Icons.command />,
  },
  {
    id: "ai", label: "AI & Notes", title: "AI & Notes", group: "ai",
    blurb: "Dictation cleanup and the Notes & Ask engine",
    keywords: "ai processing notes ask engine model apple intelligence ollama lm studio local byok api key claude codex gemini cli cleanup",
    icon: () => <Icons.cpu />,
  },
  {
    id: "mcp", label: "AI apps (MCP)", title: "AI apps", group: "ai",
    blurb: "Let Claude, ChatGPT and other apps read your library",
    keywords: "mcp model context protocol claude chatgpt cursor connect apps",
    icon: () => <Icons.mcpLogo />,
  },
  {
    id: "privacy", label: "Privacy", title: "Privacy", group: "data",
    blurb: "Storage, retention, excluded apps and telemetry",
    keywords: "privacy retention storage excluded apps context telemetry http api personalization delete erase",
    icon: () => <Icons.shield />,
  },
  {
    id: "account", label: "Support", title: "Support", group: "data",
    sub: "Get help, join the community, check your mic, and back up locally.",
    blurb: "Help, community, mic check and local backup",
    keywords: "support help community discord backup import export vault diagnostics test mic paste",
    icon: () => <Icons.support />,
  },
  // Reached through the overview, Dictation's tabs and Support; kept so deep links still land.
  { id: "overview", label: "All settings", title: "Settings", sub: "Everything you can change in Resonant, in one place.", icon: () => <Icons.gear />, hidden: true },
  { id: "writing", label: "Writing", title: "Dictation", icon: () => <Icons.pen />, hidden: true },
  { id: "vocabulary", label: "Vocabulary", title: "Dictation", icon: () => <Icons.words />, hidden: true },
  { id: "diagnostics", label: "Diagnostics", title: "Support", icon: () => <Icons.pulse />, hidden: true },
];

export const isSettingsPage = (v: string | null): v is SettingsPage => SETTINGS_PAGES.some((p) => p.id === v);

/** True while the Commands Settings page is hidden until voice commands are ready. */
export const COMMANDS_HIDDEN = SETTINGS_PAGES.some((p) => p.id === "commands" && Boolean(p.hidden));

/** Dictation's sub-tabs. Writing and Vocabulary keep their own routes (deep links), shown as tabs. */
export type DictationTab = "general" | "writing" | "vocabulary";
export const dictationTabFor = (page: SettingsPage): DictationTab | null =>
  page === "dictation" ? "general" : page === "writing" ? "writing" : page === "vocabulary" ? "vocabulary" : null;

/** Pages reached through another page's tab (or merged into it) have no sidebar row of their own. */
export function sidebarPageFor(page: SettingsPage): SettingsPage {
  if (page === "writing" || page === "vocabulary") return "dictation";
  if (page === "diagnostics") return "account";
  return page;
}

export const settingsPageMeta = (page: SettingsPage): SettingsPageMeta =>
  SETTINGS_PAGES.find((p) => p.id === sidebarPageFor(page)) ?? SETTINGS_PAGES[0]!;

/** The sidebar and overview: visible pages under their group, in sidebar order. */
export function settingsNavGroups(pages: SettingsPageMeta[] = SETTINGS_PAGES.filter((p) => !p.hidden)) {
  return SETTINGS_GROUPS.map((g) => ({ ...g, pages: pages.filter((p) => p.group === g.id) })).filter((g) => g.pages.length > 0);
}

// ── search ─────────────────────────────────────────────────────────────────

/** A section inside a page, so "Search settings…" can land on it. */
export interface SettingsSectionEntry {
  page: SettingsPage;
  label: string;
  /** The SettingsSection id to scroll to (`sec-` + its title slug). */
  anchor?: string;
  keywords?: string;
}

/** "Input & Language" → "input-language". SettingsSection ids use it, so anchors stay in sync. */
export const sectionSlug = (title: string) =>
  title.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");

const sec = (page: SettingsPage, label: string, keywords = "", title = label): SettingsSectionEntry => ({
  page, label, anchor: `sec-${sectionSlug(title)}`, keywords,
});

export const SETTINGS_SECTIONS: SettingsSectionEntry[] = [
  sec("general", "Software updates", "update version beta restart"),
  sec("general", "Application", "dock taskbar open at login startup welcome guide setup"),
  sec("general", "Sidebar", "sidebar shortcuts home dictations meetings memos"),
  sec("general", "Overlay", "notch overlay top bar"),
  sec("general", "Feedback sounds", "sounds volume chime"),
  sec("dictation", "Trigger key", "hotkey fn globe hold toggle hands-free double tap backup keys"),
  sec("dictation", "Languages", "language primed german english auto-detect switch next dictation"),
  sec("dictation", "Microphone", "mic input device priority test refresh"),
  sec("dictation", "Indicator & live preview", "indicator live preview type live text field beta"),
  sec("dictation", "Output & delivery", "paste clipboard enter auto-send direct typing accessibility"),
  sec("dictation", "Audio", "duck system audio low latency hot word wake phrase"),
  sec("dictation", "Speech model", "model parakeet download"),
  sec("dictation", "Shortcuts", "keyboard shortcuts chords"),
  { page: "writing", label: "Writing style", keywords: "cleanup polish email footer smart links personalization tone" },
  { page: "vocabulary", label: "Vocabulary", keywords: "words dictionary spelling names learned terms" },
  sec("speech-models", "Language & models", "language primed recommend best fit", "Your setup"),
  sec("speech-models", "Dictation models", "download parakeet nemotron qwen"),
  sec("speech-models", "Meeting models", "meeting transcription download"),
  sec("memos", "Memo shortcuts", "memo control chord", "Shortcuts"),
  sec("memos", "Recording & streaming", "live text save audio"),
  sec("meetings", "Calendar & detection", "calendar google icloud detect auto start"),
  sec("meetings", "While recording", "pause media while recording meeting starts"),
  sec("meetings", "Audio & notes", "notes template save audio ai notes engine"),
  sec("meetings", "Voice ID & speaker learning", "voice id speaker enroll"),
  sec("meetings", "Post-meeting webhooks", "webhook url secret deliveries"),
  sec("ai", "Notes & Ask engine", "notes ask meetings engine who handles"),
  sec("ai", "Processing mode", "mode local cloud cleanup test connection"),
  sec("privacy", "Local storage", "storage retention delete"),
  sec("privacy", "Context capture", "context excluded apps ambient"),
  sec("privacy", "Telemetry", "analytics crash reports"),
  sec("privacy", "Local HTTP API", "api token port"),
  sec("account", "Contact support", "help email bug feature"),
  sec("account", "Test your setup", "mic test paste test"),
  sec("account", "Backup & import", "backup vault export import granola otter"),
];

export interface SettingsSearchResult {
  /** Visible sidebar pages whose name, line or keywords match. */
  pages: SettingsPageMeta[];
  /** Sections inside pages that match, for jumping straight there. */
  sections: (SettingsSectionEntry & { pageLabel: string })[];
}

const words = (q: string) => q.toLowerCase().split(/\s+/).filter(Boolean);
const haystack = (...parts: (string | undefined)[]) => parts.filter(Boolean).join(" ").toLowerCase();
const matchesAll = (text: string, terms: string[]) => terms.every((t) => text.includes(t));

/** "Search settings…": every term must appear in a page's (or section's) name, line or keywords. */
export function searchSettings(query: string): SettingsSearchResult {
  const terms = words(query);
  const visible = SETTINGS_PAGES.filter((p) => !p.hidden);
  if (terms.length === 0) return { pages: visible, sections: [] };
  const pages = visible.filter((p) => matchesAll(haystack(p.label, p.title, p.sub, p.blurb, p.keywords), terms));
  const sections = SETTINGS_SECTIONS
    .filter((s) => matchesAll(haystack(s.label, s.keywords), terms))
    .map((s) => ({ ...s, pageLabel: settingsPageMeta(s.page).label }))
    .slice(0, 8);
  return { pages, sections };
}

/** True when a key press should focus "Search settings…": "/" outside any text field or menu. */
export function isSlashShortcut(e: Pick<KeyboardEvent, "key" | "metaKey" | "ctrlKey" | "altKey">, target: EventTarget | null): boolean {
  if (e.key !== "/" || e.metaKey || e.ctrlKey || e.altKey) return false;
  const el = target as HTMLElement | null;
  if (!el || typeof el.closest !== "function") return true;
  if (el.isContentEditable) return false;
  return !el.closest("input, textarea, select, [contenteditable=''], [contenteditable='true'], [role='textbox'], [role='combobox'], [role='menu'], [role='dialog']");
}
