// Where a dictation went or a meeting happened, as a brand with its official mark.
//
// Logo order (see <AppLogo>):
//   1. The app's own icon from this Mac (Swift reads it from the installed app,
//      so it is always the official, current icon).
//   2. The brand's official glyph from Simple Icons (CC0) on its brand colour.
//   3. A neutral lettered tile.
// A known website beats the browser it was open in: a dictation into
// mail.proton.me inside Chrome shows Proton Mail, not Chrome.

import type { SimpleIcon } from "simple-icons";
import {
  si1password, siAnthropic, siArc, siAsana, siBitwarden, siBluesky, siBrave, siClaude, siCursor, siDiscord, siWindsurf, siGooglegemini, siGithubcopilot, siAmp, siCline, siQwen, siLmstudio, siOpencode, siTrae, siRaycast, siPerplexity, siJetbrains, siMistralai,
  siDuckduckgo, siFigma, siFirefox, siGhostty, siGithub, siGmail, siGooglechat, siGooglechrome, siGoogledocs,
  siGooglemeet, siGooglemessages, siGotomeeting, siHey, siIcloud, siImessage, siInstagram, siIterm2, siJira,
  siKagi, siKik, siLibrewolf, siLine, siLinear, siMailbox, siMessenger, siMullvad, siNotion, siOpera,
  siProtonmail, siProton, siReddit, siSafari, siSignal, siSublimetext, siTelegram, siThreads, siTodoist,
  siTorbrowser, siTuta, siViber, siVivaldi, siWarp, siWebex, siWechat, siWhatsapp, siX, siXcode, siZedindustries,
  siZoho, siZoom,
} from "simple-icons";

import logo_chatgpt from "./logos/chatgpt.png";
import logo_codex from "./logos/codex.png";
import logo_comet from "./logos/comet.png";
import logo_conductor from "./logos/conductor.png";
import logo_dia from "./logos/dia.png";
import logo_dialpad from "./logos/dialpad.png";
import logo_fastmail from "./logos/fastmail.png";
import logo_linkedin from "./logos/linkedin.png";
import logo_missive from "./logos/missive.png";
import logo_outlook from "./logos/outlook.png";
import logo_ringcentral from "./logos/ringcentral.png";
import logo_shortwave from "./logos/shortwave.png";
import logo_slack from "./logos/slack.png";
import logo_spark from "./logos/spark.png";
import logo_superhuman from "./logos/superhuman.png";
import logo_teams from "./logos/teams.png";
import logo_vscode from "./logos/vscode.png";
import logo_whereby from "./logos/whereby.png";

export type BrandGroup = "messaging" | "mail" | "meetings" | "work" | "browsers" | "social";

/** Simple Icons that are wordmarks and blur at avatar/row size; `BrandMark` skips them. */
export const WORDMARK_BRAND_IDS = new Set(["zoom", "zohomail", "zohomeeting", "kik", "line"]);

export interface Brand {
  id: string;
  name: string;
  group: BrandGroup;
  /** macOS bundle identifiers, lowercased. */
  bundleIds?: string[];
  /** Hostnames; a match also covers subdomains. */
  hosts?: string[];
  /** Names Resonant stores for meetings or apps (lowercased). */
  names?: string[];
  icon?: SimpleIcon;
  /** Official app icon from the brand's own site, for brands Simple Icons doesn't carry. */
  image?: string;
  /** Fallback tile colour when Simple Icons has no glyph (official brand colour). */
  color?: string;
  /** False when there is no Mac app or web client to dictate into (shown in the canvas only). */
  reachable?: boolean;
}

export const BRANDS: Brand[] = [
  // ── Messaging ───────────────────────────────────────────────────────────
  { id: "whatsapp", name: "WhatsApp", group: "messaging", icon: siWhatsapp, bundleIds: ["net.whatsapp.whatsapp", "desktop.whatsapp"], hosts: ["web.whatsapp.com", "whatsapp.com"], names: ["whatsapp"] },
  { id: "signal", name: "Signal", group: "messaging", icon: siSignal, bundleIds: ["org.whispersystems.signal-desktop"], names: ["signal"] },
  { id: "telegram", name: "Telegram", group: "messaging", icon: siTelegram, bundleIds: ["ru.keepcoder.telegram", "org.telegram.desktop", "com.tdesktop.telegram"], hosts: ["web.telegram.org", "telegram.org"], names: ["telegram"] },
  { id: "imessage", name: "Messages", group: "messaging", icon: siImessage, bundleIds: ["com.apple.mobilesms", "com.apple.ichat"], names: ["messages", "imessage"] },
  { id: "messenger", name: "Messenger", group: "messaging", icon: siMessenger, bundleIds: ["com.facebook.archon", "com.facebook.messenger"], hosts: ["messenger.com"], names: ["messenger"] },
  { id: "slack", name: "Slack", group: "messaging", color: "#4A154B", bundleIds: ["com.tinyspeck.slackmacgap"], hosts: ["app.slack.com", "slack.com"], names: ["slack", "slack huddle"], image: logo_slack },
  { id: "discord", name: "Discord", group: "messaging", icon: siDiscord, bundleIds: ["com.hnc.discord", "com.hnc.discordptb", "com.hnc.discordcanary", "com.discord"], hosts: ["discord.com", "discordapp.com"], names: ["discord", "discord call"] },
  { id: "googlechat", name: "Google Chat", group: "messaging", icon: siGooglechat, hosts: ["chat.google.com"] },
  { id: "googlemessages", name: "Google Messages", group: "messaging", icon: siGooglemessages, hosts: ["messages.google.com"] },
  { id: "line", name: "LINE", group: "messaging", icon: siLine, bundleIds: ["jp.naver.line.mac"], names: ["line"] },
  { id: "viber", name: "Viber", group: "messaging", icon: siViber, bundleIds: ["com.viber.osx"], names: ["viber"] },
  { id: "wechat", name: "WeChat", group: "messaging", icon: siWechat, bundleIds: ["com.tencent.xinwechat", "com.tencent.wechat"], names: ["wechat"] },
  { id: "skype", name: "Skype", group: "messaging", color: "#00AFF0", reachable: false /* retired May 2025 */, bundleIds: ["com.skype.skype"], hosts: ["web.skype.com"], names: ["skype"] },
  { id: "kik", name: "Kik", group: "messaging", icon: siKik, names: ["kik"], reachable: false },

  // ── Mail ────────────────────────────────────────────────────────────────
  { id: "protonmail", name: "Proton Mail", group: "mail", icon: siProtonmail, bundleIds: ["ch.protonmail.desktop"], hosts: ["mail.proton.me", "mail.protonmail.com", "protonmail.com"], names: ["proton mail"] },
  { id: "gmail", name: "Gmail", group: "mail", icon: siGmail, hosts: ["mail.google.com"], names: ["gmail"] },
  { id: "applemail", name: "Mail", group: "mail", color: "#1E88F5", bundleIds: ["com.apple.mail"], names: ["mail"] },
  { id: "outlook", name: "Outlook", group: "mail", color: "#0078D4", bundleIds: ["com.microsoft.outlook"], hosts: ["outlook.live.com", "outlook.office.com", "outlook.office365.com", "outlook.office365.us"], names: ["outlook"], image: logo_outlook },
  { id: "superhuman", name: "Superhuman", group: "mail", color: "#000000", bundleIds: ["com.superhuman.electron"], hosts: ["mail.superhuman.com"], names: ["superhuman"], image: logo_superhuman },
  { id: "spark", name: "Spark", group: "mail", color: "#1D73F2", bundleIds: ["com.readdle.smartemail-mac", "com.readdle.smartemail"], names: ["spark"], image: logo_spark },
  { id: "hey", name: "HEY", group: "mail", icon: siHey, hosts: ["app.hey.com", "hey.com"], names: ["hey"] },
  { id: "fastmail", name: "Fastmail", group: "mail", color: "#0067B9", bundleIds: ["com.fastmail.mac.fastmail"], hosts: ["app.fastmail.com", "www.fastmail.com", "fastmail.com"], image: logo_fastmail },
  { id: "tuta", name: "Tuta", group: "mail", icon: siTuta, bundleIds: ["de.tutao.tutanota"], hosts: ["app.tuta.com", "mail.tuta.com", "app.tutanota.com", "mail.tutanota.com"] },
  { id: "icloudmail", name: "iCloud Mail", group: "mail", icon: siIcloud, hosts: ["icloud.com", "www.icloud.com"] },
  { id: "zohomail", name: "Zoho Mail", group: "mail", icon: siZoho, hosts: ["mail.zoho.com"] },
  { id: "mailboxorg", name: "mailbox.org", group: "mail", icon: siMailbox, hosts: ["mail.mailbox.org", "office.mailbox.org"] },
  { id: "missive", name: "Missive", group: "mail", color: "#E0564F", bundleIds: ["com.missiveapp.osx"], hosts: ["mail.missiveapp.com", "app.missiveapp.com"], image: logo_missive },
  { id: "shortwave", name: "Shortwave", group: "mail", color: "#3B5BDB", hosts: ["app.shortwave.com"], image: logo_shortwave },

  // ── Meetings ────────────────────────────────────────────────────────────
  { id: "zoom", name: "Zoom", group: "meetings", icon: siZoom, bundleIds: ["us.zoom.xos"], hosts: ["zoom.us"], names: ["zoom"] },
  { id: "googlemeet", name: "Google Meet", group: "meetings", icon: siGooglemeet, bundleIds: ["com.google.meet"], hosts: ["meet.google.com"], names: ["google meet", "meet"] },
  { id: "teams", name: "Microsoft Teams", group: "meetings", color: "#5059C9", bundleIds: ["com.microsoft.teams2", "com.microsoft.teams"], hosts: ["teams.microsoft.com", "teams.live.com"], names: ["teams", "microsoft teams"], image: logo_teams },
  { id: "webex", name: "Webex", group: "meetings", icon: siWebex, bundleIds: ["com.cisco.webexmeetingsapp", "com.webex.meetingmanager", "com.cisco.webexmeetings"], hosts: ["webex.com"], names: ["webex"] },
  { id: "facetime", name: "FaceTime", group: "meetings", color: "#34C759", bundleIds: ["com.apple.facetime"], names: ["facetime"] },
  { id: "protonmeet", name: "Proton Meet", group: "meetings", icon: siProton, hosts: ["meet.proton.me"], names: ["proton meet"] },
  { id: "gotomeeting", name: "GoTo Meeting", group: "meetings", icon: siGotomeeting, hosts: ["app.gotomeeting.com", "global.gotomeeting.com", "gotomeet.me", "meet.goto.com"], names: ["goto meeting", "gotomeeting"] },
  { id: "ringcentral", name: "RingCentral", group: "meetings", color: "#FF8800", hosts: ["app.ringcentral.com", "meetings.ringcentral.com", "v.ringcentral.com"], names: ["ringcentral"], image: logo_ringcentral },
  { id: "whereby", name: "Whereby", group: "meetings", color: "#000000", hosts: ["whereby.com"], names: ["whereby"], image: logo_whereby },
  { id: "zohomeeting", name: "Zoho Meeting", group: "meetings", icon: siZoho, hosts: ["meet.zoho.com", "meeting.zoho.com"] },
  { id: "dialpad", name: "Dialpad", group: "meetings", color: "#7C52FF", hosts: ["meetings.dialpad.com"], image: logo_dialpad },
  { id: "chime", name: "Amazon Chime", group: "meetings", color: "#232F3E", reachable: false /* retired Feb 2026 */, hosts: ["app.chime.aws"], names: ["chime", "amazon chime"] },

  // ── Work ────────────────────────────────────────────────────────────────
  { id: "linear", name: "Linear", group: "work", icon: siLinear, bundleIds: ["com.linear"], hosts: ["linear.app"], names: ["linear"] },
  { id: "notion", name: "Notion", group: "work", icon: siNotion, bundleIds: ["notion.id"], hosts: ["notion.so", "notion.com"], names: ["notion"] },
  { id: "github", name: "GitHub", group: "work", icon: siGithub, bundleIds: ["com.github.githubclient"], hosts: ["github.com"], names: ["github"] },
  { id: "jira", name: "Jira", group: "work", icon: siJira, hosts: ["atlassian.net", "jira.com"] },
  { id: "asana", name: "Asana", group: "work", icon: siAsana, hosts: ["app.asana.com"] },
  { id: "todoist", name: "Todoist", group: "work", icon: siTodoist, bundleIds: ["com.todoist.mac.todoist"], hosts: ["todoist.com"] },
  { id: "googledocs", name: "Google Docs", group: "work", icon: siGoogledocs, hosts: ["docs.google.com"] },
  { id: "figma", name: "Figma", group: "work", icon: siFigma, bundleIds: ["com.figma.desktop"], hosts: ["figma.com"], names: ["figma"] },
  { id: "claude", name: "Claude", group: "work", icon: siClaude, bundleIds: ["com.anthropic.claudefordesktop"], hosts: ["claude.ai"], names: ["claude"] },
  { id: "anthropic", name: "Anthropic", group: "work", icon: siAnthropic, hosts: ["anthropic.com"] },
  { id: "chatgpt", name: "ChatGPT", group: "work", color: "#000000", bundleIds: ["com.openai.chat"], hosts: ["chatgpt.com"], names: ["chatgpt"], image: logo_chatgpt },
  { id: "codex", name: "Codex", group: "work", color: "#000000", bundleIds: ["com.openai.codex"], names: ["codex"], image: logo_codex },
  { id: "cursor", name: "Cursor", group: "work", icon: siCursor, bundleIds: ["com.todesktop.230313mzl4w4u92"], names: ["cursor"] },
  // AI apps that connect over MCP (the AI apps screen)
  { id: "gemini", name: "Gemini", group: "work", icon: siGooglegemini, names: ["gemini", "gemini cli"] },
  { id: "githubcopilot", name: "GitHub Copilot", group: "work", icon: siGithubcopilot, names: ["github copilot", "github copilot cli"] },
  { id: "amp", name: "Amp", group: "work", icon: siAmp, names: ["amp"] },
  { id: "cline", name: "Cline", group: "work", icon: siCline, names: ["cline"] },
  { id: "qwen", name: "Qwen", group: "work", icon: siQwen, names: ["qwen", "qwen code"] },
  { id: "lmstudio", name: "LM Studio", group: "work", icon: siLmstudio, names: ["lm studio"] },
  { id: "opencode", name: "OpenCode", group: "work", icon: siOpencode, bundleIds: ["ai.opencode.desktop"], names: ["opencode"] },
  { id: "trae", name: "Trae", group: "work", icon: siTrae, names: ["trae"] },
  { id: "raycast", name: "Raycast", group: "work", icon: siRaycast, bundleIds: ["com.raycast.macos"], names: ["raycast"] },
  { id: "perplexity", name: "Perplexity", group: "work", icon: siPerplexity, names: ["perplexity"] },
  { id: "jetbrains", name: "JetBrains", group: "work", icon: siJetbrains, names: ["jetbrains", "jetbrains ai assistant", "junie"] },
  { id: "mistral", name: "Mistral", group: "work", icon: siMistralai, names: ["mistral", "mistral vibe", "le chat"] },
  { id: "windsurf", name: "Windsurf", group: "work", icon: siWindsurf, bundleIds: ["com.exafunction.windsurf"], names: ["windsurf"] },
  { id: "vscode", name: "VS Code", group: "work", color: "#007ACC", bundleIds: ["com.microsoft.vscode"], names: ["code", "visual studio code"], image: logo_vscode },
  { id: "zed", name: "Zed", group: "work", icon: siZedindustries, bundleIds: ["dev.zed.zed"], names: ["zed"] },
  { id: "xcode", name: "Xcode", group: "work", icon: siXcode, bundleIds: ["com.apple.dt.xcode"], names: ["xcode"] },
  { id: "sublime", name: "Sublime Text", group: "work", icon: siSublimetext, bundleIds: ["com.sublimetext.4"] },
  { id: "iterm", name: "iTerm2", group: "work", icon: siIterm2, bundleIds: ["com.googlecode.iterm2"], names: ["iterm2", "iterm"] },
  { id: "warp", name: "Warp", group: "work", icon: siWarp, bundleIds: ["dev.warp.warp-stable"], names: ["warp"] },
  { id: "ghostty", name: "Ghostty", group: "work", icon: siGhostty, bundleIds: ["com.mitchellh.ghostty"], names: ["ghostty"] },
  { id: "terminal", name: "Terminal", group: "work", color: "#000000", bundleIds: ["com.apple.terminal"], names: ["terminal"] },
  { id: "conductor", name: "Conductor", group: "work", color: "#000000", bundleIds: ["com.conductor.app"], names: ["conductor"], image: logo_conductor },
  { id: "notes", name: "Notes", group: "work", color: "#FFCC00", bundleIds: ["com.apple.notes"], names: ["notes"] },
  { id: "1password", name: "1Password", group: "work", icon: si1password, bundleIds: ["com.1password.1password", "com.agilebits.onepassword7"] },
  { id: "bitwarden", name: "Bitwarden", group: "work", icon: siBitwarden, bundleIds: ["com.bitwarden.desktop"] },

  // ── Social ──────────────────────────────────────────────────────────────
  { id: "x", name: "X", group: "social", icon: siX, hosts: ["x.com", "twitter.com"] },
  { id: "linkedin", name: "LinkedIn", group: "social", color: "#0A66C2", hosts: ["linkedin.com"], image: logo_linkedin },
  { id: "instagram", name: "Instagram", group: "social", icon: siInstagram, hosts: ["instagram.com"] },
  { id: "threads", name: "Threads", group: "social", icon: siThreads, hosts: ["threads.net", "threads.com"] },
  { id: "bluesky", name: "Bluesky", group: "social", icon: siBluesky, hosts: ["bsky.app"] },
  { id: "reddit", name: "Reddit", group: "social", icon: siReddit, hosts: ["reddit.com"] },

  // ── Browsers (used only when the site isn't one we know) ────────────────
  { id: "chrome", name: "Chrome", group: "browsers", icon: siGooglechrome, bundleIds: ["com.google.chrome", "com.google.chrome.canary"], names: ["google chrome", "chrome"] },
  { id: "safari", name: "Safari", group: "browsers", icon: siSafari, bundleIds: ["com.apple.safari", "com.apple.safaritechnologypreview"], names: ["safari"] },
  { id: "firefox", name: "Firefox", group: "browsers", icon: siFirefox, bundleIds: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"], names: ["firefox"] },
  { id: "arc", name: "Arc", group: "browsers", icon: siArc, bundleIds: ["company.thebrowser.browser"], names: ["arc"] },
  { id: "dia", name: "Dia", group: "browsers", color: "#000000", bundleIds: ["company.thebrowser.dia"], names: ["dia"], image: logo_dia },
  { id: "comet", name: "Comet", group: "browsers", color: "#1F1F1F", bundleIds: ["ai.perplexity.comet"], names: ["comet"], image: logo_comet },
  { id: "brave", name: "Brave", group: "browsers", icon: siBrave, bundleIds: ["com.brave.browser", "com.brave.browser.beta", "com.brave.browser.nightly"], names: ["brave browser", "brave"] },
  { id: "edge", name: "Edge", group: "browsers", color: "#0C59A4", bundleIds: ["com.microsoft.edgemac", "com.microsoft.edgemac.beta", "com.microsoft.edgemac.dev", "com.microsoft.edgemac.canary"], names: ["microsoft edge", "edge"] },
  { id: "opera", name: "Opera", group: "browsers", icon: siOpera, bundleIds: ["com.operasoftware.opera", "com.operasoftware.operagx"], names: ["opera"] },
  { id: "vivaldi", name: "Vivaldi", group: "browsers", icon: siVivaldi, bundleIds: ["com.vivaldi.vivaldi"], names: ["vivaldi"] },
  { id: "duckduckgo", name: "DuckDuckGo", group: "browsers", icon: siDuckduckgo, bundleIds: ["com.duckduckgo.macos.browser"], names: ["duckduckgo"] },
  { id: "orion", name: "Orion", group: "browsers", icon: siKagi, bundleIds: ["com.kagi.kagimacos"], names: ["orion"] },
  { id: "tor", name: "Tor Browser", group: "browsers", icon: siTorbrowser, bundleIds: ["org.torproject.torbrowser"] },
  { id: "librewolf", name: "LibreWolf", group: "browsers", icon: siLibrewolf, bundleIds: ["org.mozilla.librewolf", "io.gitlab.librewolf-community"] },
  { id: "mullvad", name: "Mullvad Browser", group: "browsers", icon: siMullvad, bundleIds: ["net.mullvad.mullvadbrowser"] },
];

const byBundle = new Map<string, Brand>();
const byName = new Map<string, Brand>();
for (const b of BRANDS) {
  b.bundleIds?.forEach((id) => byBundle.set(id, b));
  b.names?.forEach((n) => byName.set(n, b));
  byName.set(b.name.toLowerCase(), b);
}

function hostOf(url: string | null | undefined): string | null {
  if (!url) return null;
  try { return new URL(url.includes("://") ? url : `https://${url}`).hostname.toLowerCase().replace(/^www\./, ""); }
  catch { return null; }
}

function brandForHost(host: string): Brand | undefined {
  // Longest host first so meet.proton.me wins over proton.me-style matches.
  let best: Brand | undefined;
  let bestLen = 0;
  for (const b of BRANDS) {
    for (const h of b.hosts ?? []) {
      const hh = h.replace(/^www\./, "");
      if ((host === hh || host.endsWith("." + hh)) && hh.length > bestLen) { best = b; bestLen = hh.length; }
    }
  }
  return best;
}

export interface BrandSource { bundleId?: string | null; url?: string | null; appName?: string | null }

export function resolveBrand(src: BrandSource): Brand | undefined {
  const host = hostOf(src.url);
  if (host) { const b = brandForHost(host); if (b) return b; }
  if (src.bundleId) { const b = byBundle.get(src.bundleId.toLowerCase()); if (b) return b; }
  if (src.appName) { const b = byName.get(src.appName.trim().toLowerCase()); if (b) return b; }
  return undefined;
}

/** Display name: the brand when known (a site beats its browser), else the stored app name. */
export function displayName(src: BrandSource): string | null {
  return resolveBrand(src)?.name ?? src.appName ?? null;
}

export const GROUP_LABEL: Record<BrandGroup, string> = {
  messaging: "Messaging", mail: "Mail", meetings: "Meetings", work: "Work", social: "Social", browsers: "Browsers",
};
