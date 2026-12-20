import type { AIStatus, WritingStyleRule, WritingStyleScope } from "./bridge";

// Writing style rules: pure data and functions behind Settings › Dictation ›
// Advanced › Writing style rules. The preview mirrors the native rule engines
// (WritingStyleRule.swift, writing_style.rs) on fixed samples.

export type Surface = Exclude<WritingStyleScope, "app">;
export type Polish = "verbatim" | "clean" | "polished";
export type DefaultPolish = { chat?: string; email?: string; other?: string };

export const SURFACES: readonly { scope: Surface; id: string; label: string; hint: string; winHint?: string }[] = [
  { scope: "chat", id: "surface-chat", label: "Messages", hint: "Slack, Discord, Teams, Messages", winHint: "Slack, Discord, Teams, WhatsApp" },
  { scope: "email", id: "surface-email", label: "Email", hint: "Gmail, Outlook, Mail" },
  { scope: "other", id: "surface-other", label: "Everything else", hint: "Docs, notes, code editors" },
];

export const APP_PRESETS: readonly { match: string; label: string }[] = [
  { match: "Slack", label: "Slack" },
  { match: "Discord", label: "Discord" },
  { match: "mail.google.com", label: "Gmail" },
  { match: "Linear", label: "Linear" },
  { match: "Cursor", label: "Cursor" },
];

/** The apps keep 32 rules and drop the rest, so leave room for the three surfaces. */
export const MAX_APP_RULES = 32 - SURFACES.length;
export const MAX_NOTE = 240;
export const MAX_MATCH = 120;
export const MAX_LABEL = 80;

const POLISH_LABELS: Record<Polish, string> = { verbatim: "Verbatim", clean: "Clean", polished: "Polished" };

const blankRule = (id: string, scope: WritingStyleScope, label: string): WritingStyleRule => ({
  id,
  scope,
  appMatch: null,
  label,
  polishLevel: null,
  openingCase: "default",
  trailingPeriod: "default",
  autoBullets: "default",
  instruction: "",
  enabled: true,
});

export const surfaceRule = (rules: WritingStyleRule[], surface: (typeof SURFACES)[number]): WritingStyleRule =>
  rules.find((r) => r.scope === surface.scope) ?? blankRule(surface.id, surface.scope, surface.label);

let counter = 0;
export const appRule = (match: string, label = ""): WritingStyleRule => ({
  ...blankRule(`app-${Date.now().toString(36)}-${(counter++).toString(36)}`, "app", label.trim() || match),
  appMatch: match,
});

const normMatch = (value: string | null | undefined): string =>
  (value ?? "").trim().toLowerCase();

const sameAppMatch = (a: string | null | undefined, b: string | null | undefined): boolean =>
  normMatch(a) === normMatch(b);

/** Appends an app rule only when its normalized target isn't already covered and the limit allows. */
export function addAppRule(rules: WritingStyleRule[], rule: WritingStyleRule): WritingStyleRule[] {
  if (rule.scope !== "app") return rules;
  const cleaned = cleanMatch(rule.appMatch ?? "");
  if (!cleaned || rules.some((r) => r.id === rule.id) || findByMatch(rules, cleaned)) return rules;
  if (rules.filter((r) => r.scope === "app").length >= MAX_APP_RULES) return rules;
  return [...rules, { ...rule, appMatch: cleaned }];
}

function patchAppRule(
  rules: WritingStyleRule[],
  rule: WritingStyleRule,
  patch: Partial<WritingStyleRule>,
): WritingStyleRule[] {
  const existing = rules.find((r) => r.id === rule.id && r.scope === "app");
  if (!existing || !sameAppMatch(existing.appMatch, rule.appMatch)) return rules;
  if (patch.appMatch === undefined) {
    return rules.map((r) => (r.id === existing.id ? { ...existing, ...patch } : r));
  }
  if (!patch.appMatch) return rules;
  const nextMatch = cleanMatch(patch.appMatch);
  if (!nextMatch || findByMatch(rules, nextMatch, existing.id)) return rules;
  return rules.map((r) => (r.id === existing.id ? { ...existing, ...patch, appMatch: nextMatch } : r));
}

/** Applies an edit. A surface with no stored rule yet gets clean defaults; app edits require matching target identity. */
export function patchRule(rules: WritingStyleRule[], rule: WritingStyleRule, patch: Partial<WritingStyleRule>): WritingStyleRule[] {
  if (rule.scope === "app") return patchAppRule(rules, rule, patch);
  const existing = rules.find((r) => r.id === rule.id || r.scope === rule.scope);
  if (existing) return rules.map((r) => (r.id === existing.id ? { ...existing, ...patch } : r));
  const def = SURFACES.find((s) => s.scope === rule.scope);
  const fresh = def ? blankRule(def.id, rule.scope, def.label) : blankRule(rule.id, rule.scope, rule.label);
  return [{ ...fresh, ...patch }, ...rules];
}

/** Removes a rule only when its current committed target still matches the UI's target. */
export function removeRule(rules: WritingStyleRule[], rule: WritingStyleRule): WritingStyleRule[] {
  const existing = rules.find((r) => r.id === rule.id);
  if (!existing) return rules;
  if (rule.scope === "app" && !sameAppMatch(existing.appMatch, rule.appMatch)) return rules;
  return rules.filter((r) => r.id !== rule.id);
}

const HOST_LABEL = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/;
const BUNDLE_LABEL = /^[a-z0-9](?:[a-z0-9_-]*[a-z0-9])?$/;
const REVERSE_DNS_PREFIX = /^(?:com|org|net|win|us|ru|company)\./i;

function isValidPort(portText: string): boolean {
  if (!portText) return true;
  const port = Number(portText);
  return Number.isInteger(port) && port >= 1 && port <= 65535;
}

function normalizeHostname(rawHostname: string): string {
  const host = rawHostname.toLowerCase().replace(/\.$/, "").replace(/^www\./, "");
  if (host === "localhost") return host;
  const labels = host.split(".");
  return labels.length >= 2 && labels.every((l) => HOST_LABEL.test(l)) ? host : "";
}

function extractValidHost(urlText: string): string {
  if (/\s/.test(urlText)) return "";
  try {
    const parsed = new URL(urlText);
    const isHttp = parsed.protocol === "http:" || parsed.protocol === "https:";
    if (!isHttp || !isValidPort(parsed.port)) return "";
    return normalizeHostname(parsed.hostname);
  } catch {
    return "";
  }
}

function hasValidHostColon(text: string): boolean {
  const delimIdx = text.search(/[/:?#]/);
  if (delimIdx < 0 || text[delimIdx] !== ":") return true;
  return /^\d+(?:$|[/?#])/.test(text.slice(delimIdx + 1));
}

function cleanUrlLikeMatch(text: string): string {
  if (/\s/.test(text) || text.includes("@") || !hasValidHostColon(text)) return "";
  return extractValidHost(`https://${text}`);
}

function isBundleOrExeMatch(text: string): boolean {
  const lower = text.toLowerCase();
  if (CHAT_BUNDLES.has(lower) || EMAIL_BUNDLES.has(lower)) return true;
  if (!lower.endsWith(".exe") && !REVERSE_DNS_PREFIX.test(lower)) return false;
  const labels = lower.split(".");
  return labels.length >= 2 && labels.every((l) => BUNDLE_LABEL.test(l));
}

/** A pasted URL or host/path ("https://www.linear.app/example-workspace", "www.linear.app/example-workspace", "BÜCHER.de")
 *  becomes its bare lowercase host ("linear.app", "xn--bcher-kva.de"); malformed hosts or unsupported schemes return "". */
export function cleanMatch(raw: string): string {
  const text = raw.trim().replace(/\s+/g, " ");
  if (!text) return "";
  if (/^[a-z][a-z0-9+.-]*:\/\//i.test(text)) return extractValidHost(text);
  if (text.startsWith("//")) return extractValidHost(`https:${text}`);
  if (/[/:?#@]/.test(text)) return cleanUrlLikeMatch(text);
  if (!/\s/.test(text) && (text.includes(".") || text.toLowerCase() === "localhost")) {
    return isBundleOrExeMatch(text) ? text : extractValidHost(`https://${text}`);
  }
  return text;
}

export const findByMatch = (rules: WritingStyleRule[], match: string, exceptId?: string) =>
  rules.find((r) => r.scope === "app" && r.id !== exceptId && (r.appMatch ?? "").toLowerCase() === match.toLowerCase());

/** Why Windows skips per-app and per-surface rules right now, or null when active. */
export function rulesContextPausedReason(
  s: { hipaaMode?: boolean; contextMetadataEnabled?: boolean } | null | undefined,
  windowsPlatform: boolean,
): string | null {
  if (!windowsPlatform || !s) return null;
  if (s.hipaaMode) {
    return "Writing style rules are paused while HIPAA mode is on, because Resonant doesn’t read the active app or site. Dictations use the “Everything else” writing style.";
  }
  if (s.contextMetadataEnabled === false) {
    return "Writing style rules are paused while App context is off in Privacy, because Resonant can’t detect the active app or site. Dictations use the “Everything else” writing style.";
  }
  return null;
}

/** "Lowercase · No period · AI note", or "Using defaults" (with Off/Paused prefix when inactive). */
export function ruleSummary(rule: WritingStyleRule, rulesPaused = false): string {
  const parts = [
    rule.scope === "app" && rule.polishLevel ? POLISH_LABELS[rule.polishLevel] : "",
    { default: "", lowercase: "Lowercase", sentence_case: "Sentence case" }[rule.openingCase],
    { default: "", omit: "No period", always: "Always period" }[rule.trailingPeriod],
    rule.autoBullets === "off" ? "No bullets" : "",
    rule.instruction ? "AI note" : "",
  ].filter(Boolean);
  const text = parts.length > 0 ? parts.join(" · ") : "Using defaults";
  if (!rule.enabled) return `Off · ${text}`;
  return rulesPaused ? `Paused · ${text}` : text;
}

const BROWSER_MATCHES = new Set([
  "chrome", "google chrome", "google chrome beta", "google chrome dev", "google chrome canary",
  "chrome beta", "chrome dev", "chrome canary", "chromium", "safari", "safari technology preview",
  "firefox", "mozilla firefox", "firefox developer edition", "firefox nightly",
  "edge", "microsoft edge", "microsoft edge beta", "microsoft edge dev", "microsoft edge canary",
  "msedge", "arc", "dia", "brave", "brave browser", "brave beta", "brave nightly",
  "vivaldi", "opera", "opera gx", "opera beta", "opera developer", "zen", "zen browser",
  "duckduckgo", "orion", "comet", "airc", "sigmaos", "wavebox", "librewolf", "waterfox",
  "sidekick", "shift", "tor browser", "com.google.chrome", "com.apple.safari",
  "com.apple.safaritechnologypreview", "org.mozilla.firefox", "com.microsoft.edgemac",
  "company.thebrowser.browser", "company.thebrowser.dia", "com.brave.browser",
  "com.vivaldi.vivaldi", "com.operasoftware.opera", "com.duckduckgo.macos.browser",
  "ai.perplexity.comet", "com.aircbrowser.airc", "app.zen-browser.desktop",
  "io.github.nicholasbeach.zen-browser", "org.chromium.chromium", "com.kagi.orion",
]);
const BROWSER_BUNDLE_PREFIXES = [
  "com.google.chrome.", "com.brave.browser.", "com.microsoft.edgemac.", "org.mozilla.firefox",
  "com.vivaldi.vivaldi.", "com.operasoftware.opera", "com.kagi.orion.", "com.sigmaos.",
  "com.wavebox.", "org.torproject.torbrowser", "net.mullvad.mullvadbrowser",
  "org.mozilla.librewolf", "io.gitlab.librewolf", "net.waterfox.", "com.pushplaylabs.sidekick",
  "com.rdbrck.shift",
];
export const CHAT_HOSTS = new Set([
  "slack.com", "discord.com", "teams.microsoft.com", "whatsapp.com", "telegram.org",
  "messenger.com", "messages.google.com", "chat.google.com", "x.com", "twitter.com",
  "reddit.com", "linkedin.com", "news.ycombinator.com", "bsky.app", "mastodon.social",
  "threads.net", "threads.com",
]);
const CHAT_BUNDLES = new Set([
  "com.tinyspeck.slackmacgap", "com.microsoft.teams", "com.microsoft.teams2", "com.hnc.discord",
  "org.whispersystems.signal-desktop", "ru.keepcoder.telegram", "net.whatsapp.whatsapp",
  "com.apple.messages", "com.apple.mobilesms", "im.riot.app", "com.mattermost.desktop",
  "org.zulip.zulip-electron", "com.facebook.archon", "com.facebook.archon.developerid",
  "com.beeper.beeper-desktop",
]);
export const EXACT_CHAT_APPS = new Set(["messages", "teams", "threads", "x"]);
export const CHAT_APPS = new Set([
  "slack", "discord", "ms-teams", "microsoft teams", "whatsapp", "telegram",
  "signal", "messenger", "imessage", "apple messages", "google messages", "google chat",
  "element", "mattermost", "zulip", "twitter", "reddit", "linkedin",
  "hacker news", "mastodon", "bluesky", "beeper",
]);
export const EMAIL_HOSTS = new Set([
  "mail.google.com", "outlook.office.com", "outlook.office365.com", "outlook.office365.us",
  "outlook.office365.de", "partner.outlook.cn", "outlook.live.com", "outlook.cloud.microsoft",
  "mail.yahoo.com", "mail.proton.me", "mail.protonmail.com", "app.tuta.com", "mail.tuta.com",
  "app.tutanota.com", "mail.tutanota.com", "mail.aol.com", "mail.superhuman.com",
  "app.fastmail.com", "app.hey.com", "office.mailbox.org", "mail.mailbox.org",
  "app.mailfence.com", "mail.mailfence.com", "mail.missiveapp.com", "app.missiveapp.com",
  "app.shortwave.com",
]);
const REGIONAL_EMAIL_HOST = /^(?:mail\.zoho|(?:(?:[a-z0-9-]+\.)*navigator|3c(?:-[a-z0-9]+)?|mail|webmail)\.gmx)\.[a-z]{2,3}(?:\.[a-z]{2})?$/;
const PATH_SCOPED_EMAIL_HOSTS = new Set(["icloud.com", "fastmail.com", "mailfence.com"]);
const CUSTOM_EMAIL_HOST_PREFIXES = ["mail.", "webmail.", "owa.", "exchange.", "outlook."];
const EMAIL_BUNDLES = new Set([
  "com.apple.mail", "com.microsoft.outlook", "com.readdle.smartemail-mac", "org.mozilla.thunderbird",
]);
const EMAIL_APPS = new Set([
  "mail", "apple mail", "gmail", "outlook", "olk", "superhuman", "spark", "airmail",
  "fastmail", "hey", "proton mail", "protonmail", "tuta", "tutanota", "yahoo mail",
  "icloud mail", "zoho mail", "aol mail", "gmx", "thunderbird", "canary mail",
  "mailmate", "postbox", "em client", "emclient", "missive", "mimestream",
  "polymail", "shortwave", "mailspring", "mailbird", "smartemail",
]);

function isBrowserMatch(m: string, stem: string): boolean {
  if (BROWSER_MATCHES.has(m) || BROWSER_MATCHES.has(stem)) return true;
  if (m.includes(".app.") || m.includes(".webapp.")) return false;
  return BROWSER_BUNDLE_PREFIXES.some((prefix) => m.startsWith(prefix));
}

function matchesHostSet(matchLower: string, hosts: Set<string>): boolean {
  if (hosts.has(matchLower)) return true;
  for (const h of hosts) if (matchLower.endsWith(`.${h}`)) return true;
  return false;
}

const TRAILING_ALNUM = /[\p{L}\p{N}]$/u;
const LEADING_ALNUM = /^[\p{L}\p{N}]/u;

function containsOnTokenBoundary(text: string, token: string): boolean {
  if (!text || !token) return false;
  let idx = text.indexOf(token);
  while (idx >= 0) {
    const validStart = idx === 0 || !TRAILING_ALNUM.test(text.slice(0, idx));
    const end = idx + token.length;
    const validEnd = end === text.length || !LEADING_ALNUM.test(text.slice(end));
    if (validStart && validEnd) return true;
    idx = text.indexOf(token, idx + 1);
  }
  return false;
}

const EMPTY_APPS = new Set<string>();

function matchesAppSet(
  matchLower: string,
  stem: string,
  apps: Set<string>,
  exactApps: Set<string> = EMPTY_APPS,
): boolean {
  if (exactApps.has(matchLower) || exactApps.has(stem)) return true;
  if (apps.has(matchLower) || apps.has(stem)) return true;
  if (matchLower.includes(".") && !matchLower.endsWith(".exe")) return false;
  for (const token of apps) {
    if (containsOnTokenBoundary(stem, token)) return true;
  }
  return false;
}

function hasDescendantHost(parentHost: string, hosts: Set<string>): boolean {
  const suffix = `.${parentHost}`;
  for (const h of hosts) if (h.endsWith(suffix)) return true;
  return false;
}

function directHostSurfaces(host: string): Surface[] {
  if (matchesHostSet(host, CHAT_HOSTS)) return ["chat"];
  if (matchesHostSet(host, EMAIL_HOSTS) || REGIONAL_EMAIL_HOST.test(host)) return ["email"];
  if (PATH_SCOPED_EMAIL_HOSTS.has(host) || CUSTOM_EMAIL_HOST_PREFIXES.some((p) => host.startsWith(p))) {
    return ["email", "other"];
  }
  return ["other"];
}

function descendantHostSurfaces(host: string): Surface[] {
  const out: Surface[] = [];
  if (hasDescendantHost(host, CHAT_HOSTS)) out.push("chat");
  if (
    hasDescendantHost(host, EMAIL_HOSTS) ||
    hasDescendantHost(host, PATH_SCOPED_EMAIL_HOSTS) ||
    REGIONAL_EMAIL_HOST.test(`mail.${host}`)
  ) {
    out.push("email");
  }
  return out;
}

function hostSurfaces(host: string): Surface[] {
  return [...new Set([...directHostSurfaces(host), ...descendantHostSurfaces(host)])];
}

function appMatchSurfaces(rawMatch: string): Surface[] {
  const m = rawMatch.trim().toLowerCase().replace(/^www\./, "");
  if (!m) return ["other"];
  const stem = m.replace(/^win\./, "").replace(/\.exe$/, "");
  if (isBrowserMatch(m, stem)) return ["chat", "email", "other"];
  if (CHAT_BUNDLES.has(m)) return ["chat"];
  if (EMAIL_BUNDLES.has(m)) return ["email"];
  if (m.includes(".") && !m.endsWith(".exe")) return hostSurfaces(m);
  if (matchesAppSet(m, stem, CHAT_APPS, EXACT_CHAT_APPS)) return ["chat"];
  return matchesAppSet(m, stem, EMAIL_APPS) ? ["email"] : ["other"];
}

/** The surface a rule's target belongs to (ignoring editable labels). */
function likelySurface(rule: WritingStyleRule): Surface {
  if (rule.scope !== "app") return rule.scope;
  const surfaces = appMatchSurfaces(rule.appMatch ?? "");
  return surfaces.length === 1 ? surfaces[0] : "other";
}

const toPolish = (raw: string | undefined): Polish => (raw === "verbatim" || raw === "polished" ? raw : "clean");
const surfacePolish = (rule: WritingStyleRule, defaults: DefaultPolish = {}): Polish => toPolish(defaults[likelySurface(rule)]);
const rulePolish = (rule: WritingStyleRule, defaults?: DefaultPolish): Polish =>
  rule.scope === "app" && rule.polishLevel ? rule.polishLevel : surfacePolish(rule, defaults);

function multiSurfacePausedReason(
  surfaces: Surface[],
  defaults: DefaultPolish = {},
  isBrowser: boolean,
): string | null {
  const levels = surfaces.map((s) => toPolish(defaults[s]));
  if (levels.every((l) => l === "verbatim")) {
    return isBrowser ? "Paused while every surface style is Verbatim." : "Paused while the style is Verbatim.";
  }
  if (!levels.some((l) => l === "verbatim")) return null;
  return isBrowser ? "Paused on sites whose surface style is Verbatim." : "Paused on pages whose surface style is Verbatim.";
}

function appPausedReason(rule: WritingStyleRule, defaults?: DefaultPolish): string | null {
  if (rule.polishLevel) return rule.polishLevel === "verbatim" ? "Paused while the style is Verbatim." : null;
  const raw = (rule.appMatch ?? "").trim().toLowerCase().replace(/^www\./, "");
  const stem = raw.replace(/^win\./, "").replace(/\.exe$/, "");
  const surfaces = appMatchSurfaces(raw);
  if (surfaces.length > 1) return multiSurfacePausedReason(surfaces, defaults, isBrowserMatch(raw, stem));
  return toPolish(defaults?.[surfaces[0]]) === "verbatim" ? "Paused while the style is Verbatim." : null;
}

type DictationAIStatus = Partial<Omit<AIStatus, "localAI" | "byok" | "appleIntelligence">> &
  Pick<AIStatus, "dictationCleanupEnabled" | "resolvedDictation"> & {
    localAI?: { reachable?: boolean } | null;
    byok?: { hasKey?: boolean } | null;
    appleIntelligence?: { available?: boolean } | null;
  };

function resolvedEngineReady(ai: DictationAIStatus): boolean {
  switch (ai.resolvedDictation.engineId) {
    case "offline":
    case "cli":
      return false;
    case "local_ai":
      return ai.localAI?.reachable !== false;
    case "byok":
      return ai.byok?.hasKey !== false;
    case "apple":
      return ai.appleIntelligence?.available !== false;
    default:
      return true;
  }
}

/** Whether dictation AI cleanup can actually run right now, accounting for engine availability and keys. */
export function isDictationAICleanupAvailable(ai: DictationAIStatus | null | undefined): boolean | undefined {
  if (!ai) return undefined;
  if (!ai.dictationCleanupEnabled || ai.resolvedDictation.isAvailable === false) return false;
  return resolvedEngineReady(ai);
}

/** Why the AI note does nothing right now (or varies per site), or null when it applies. */
export function notePaused(rule: WritingStyleRule, aiCleanupEnabled = true, defaults?: DefaultPolish): string | null {
  if (!aiCleanupEnabled) return "Paused while AI cleanup is off.";
  if (rule.scope !== "app") {
    return toPolish(defaults?.[rule.scope]) === "verbatim" ? "Paused while the style is Verbatim." : null;
  }
  return appPausedReason(rule, defaults);
}

type Sample = Record<Polish, string> & { bullets: string; inline: string };

const SAMPLES: Record<Surface, Sample> = {
  chat: {
    verbatim: "Um yeah sounds good, I can I can send the deck before lunch",
    clean: "Yeah, sounds good, I can send the deck before lunch",
    polished: "Sounds good, I’ll send the deck before lunch",
    bullets: "Before Friday we still need:\n• the new copy\n• a demo clip\n• your sign-off",
    inline: "Before Friday we still need the new copy, a demo clip and your sign-off",
  },
  email: {
    verbatim: "Thanks for the uh the quick reply, Tuesday at ten works for us",
    clean: "Thanks for the quick reply, Tuesday at ten works for us",
    polished: "Thanks for the quick reply. Tuesday at ten works for us",
    bullets: "Please bring these on Tuesday:\n• the signed contract\n• the budget\n• a project timeline",
    inline: "Please bring the signed contract, the budget and a project timeline on Tuesday",
  },
  other: {
    verbatim: "The export button should uh should stay disabled until the file is ready",
    clean: "The export button should stay disabled until the file is ready",
    polished: "Keep the export button disabled until the file is ready",
    bullets: "Ship these this week:\n• the export fix\n• faster search\n• the new icons",
    inline: "Ship the export fix, faster search and the new icons this week",
  },
};

const withFirst = (text: string, change: (c: string) => string) => change(text.charAt(0)) + text.slice(1);

/** The overrides themselves, on text that has no abbreviations, links or names to protect. */
function applyOverrides(text: string, rule: WritingStyleRule, autoPunctuation: boolean): string {
  let out = text;
  if (rule.openingCase === "lowercase") out = withFirst(out, (c) => c.toLowerCase());
  if (rule.openingCase === "sentence_case") out = withFirst(out, (c) => c.toUpperCase());
  if (!autoPunctuation) return out;
  if (rule.trailingPeriod === "omit") return out.replace(/\.$/, "");
  return rule.trailingPeriod === "always" ? out.replace(/\.?$/, ".") : out;
}

/** A sample without and with the rule. The "before" text starts out so that each override has something to change. */
export function rulePreview(rule: WritingStyleRule, defaults?: DefaultPolish, autoPunctuation = true): { before: string; after: string } {
  const sample = SAMPLES[likelySurface(rule)];
  const noBullets = rule.autoBullets === "off";
  const start = (text: string) => (rule.openingCase === "sentence_case" ? withFirst(text, (c) => c.toLowerCase()) : text);
  const end = (text: string) => (rule.trailingPeriod === "always" || !autoPunctuation ? text : `${text}.`);

  const before = noBullets ? start(sample.bullets) : end(start(sample[surfacePolish(rule, defaults)]));
  const raw = noBullets ? sample.inline : sample[rulePolish(rule, defaults)];
  return { before, after: applyOverrides(end(start(raw)), rule, autoPunctuation) };
}
