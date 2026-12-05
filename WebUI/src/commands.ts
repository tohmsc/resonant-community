import type {
  AICommandFolderBinding,
  CommandReplyMode,
  CommandTarget,
  CommandTargetKind,
  CommandWebhookAuthMode,
  CommandWebhookDTO,
  CommandWebhookPayloadFormat,
  CommandWebhookPreset,
  FeedItem,
} from "./bridge";

// Voice-command routing: which bot or webhook a spoken command goes to. An
// explicit bot wins; then an enabled webhook's spoken prefix; then the most
// specific folder rule; then the default target. Mirrors Swift & Rust.

export const FALLBACK_BOT_ID = "claude-code";

export interface WebhookPresetInfo {
  id: CommandWebhookPreset;
  label: string;
  tagline: string;
  defaultName: string;
  defaultAuthMode: CommandWebhookAuthMode;
  defaultPayloadFormat: CommandWebhookPayloadFormat;
  defaultAuthHeaderName?: string;
  defaultSignaturePrefix?: string;
  urlPlaceholder: string;
  hint: string;
}

export const WEBHOOK_PRESETS: WebhookPresetInfo[] = [
  {
    id: "grokbot",
    label: "GrokBot",
    tagline: "Cloud routine or webhook",
    defaultName: "GrokBot",
    defaultAuthMode: "bearer",
    defaultPayloadFormat: "text",
    urlPlaceholder: "https://api2.cursor.sh/automations/webhook/...",
    hint: "Connect GrokBot in 2 steps: open GrokBot for your link, then paste your Webhook key.",
  },
  {
    id: "openclaw",
    label: "OpenClaw",
    tagline: "Local gateway or remote agent",
    defaultName: "OpenClaw",
    defaultAuthMode: "bearer",
    defaultPayloadFormat: "message",
    urlPlaceholder: "http://127.0.0.1:18789/hooks/agent",
    hint: "Connect a local OpenClaw gateway on localhost or an HTTPS endpoint.",
  },
  {
    id: "agent-thread",
    label: "Agent",
    tagline: "Coding thread or workflow",
    defaultName: "Coding Agent",
    defaultAuthMode: "none",
    defaultPayloadFormat: "text",
    defaultAuthHeaderName: "X-Signature-256",
    defaultSignaturePrefix: "sha256=",
    urlPlaceholder: "https://hooks.example.com/threads/...",
    hint: "Send instructions directly to a cloud agent or workflow webhook.",
  },
  {
    id: "custom",
    label: "Custom",
    tagline: "Any HTTPS or localhost endpoint",
    defaultName: "Custom Webhook",
    defaultAuthMode: "hmac",
    defaultPayloadFormat: "envelope",
    defaultAuthHeaderName: "X-Resonant-Signature",
    defaultSignaturePrefix: "sha256=",
    urlPlaceholder: "https://your-server.example.com/resonant/command",
    hint: "POST JSON over HTTPS (or localhost) with Bearer, header, or HMAC auth.",
  },
];

export function isLoopbackHostname(host: string): boolean {
  const clean = host.trim().toLowerCase().replace(/^\[|\]$/g, "");
  return clean === "localhost" || clean === "127.0.0.1" || clean === "::1";
}

export function validateWebhookUrl(raw: string): { ok: boolean; host?: string; isLocalhost?: boolean; error?: string } {
  const trimmed = raw.trim();
  if (!trimmed) return { ok: false, error: "Enter a webhook URL." };
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return { ok: false, error: "Enter a valid URL starting with https:// or http://localhost." };
  }
  const host = parsed.hostname;
  if (!host) return { ok: false, error: "Webhook URL must include a host." };
  const isLocal = isLoopbackHostname(host);
  if (parsed.protocol === "https:") {
    return { ok: true, host: parsed.host, isLocalhost: isLocal };
  }
  if (parsed.protocol === "http:" && isLocal) {
    return { ok: true, host: parsed.host, isLocalhost: true };
  }
  if (parsed.protocol === "http:") {
    return { ok: false, error: "Remote webhooks must use https:// (http:// is allowed only for localhost / 127.0.0.1)." };
  }
  return { ok: false, error: "Webhook URL must use https:// (or http://localhost)." };
}

export function webhookEndpointOrigin(raw: string): string | null {
  const checked = validateWebhookUrl(raw);
  if (!checked.ok) return null;
  try {
    const parsed = new URL(raw.trim());
    const protocol = parsed.protocol.toLowerCase();
    const port = parsed.port || (protocol === "https:" ? "443" : "80");
    const bareHost = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, "");
    const formattedHost = bareHost.includes(":") ? `[${bareHost}]` : bareHost;
    return `${protocol}//${formattedHost}:${port}`;
  } catch {
    return null;
  }
}

export interface SpokenPrefixMatch {
  webhookId: string;
  prefix: string;
  strippedPrompt: string;
}

/** Matches an optional spoken prefix (e.g. "Fig, check my email") on enabled webhooks. */
export function matchSpokenPrefix(
  prompt: string | null | undefined,
  webhooks: Pick<CommandWebhookDTO, "id" | "triggerPrefix" | "enabled">[] | null | undefined,
): SpokenPrefixMatch | null {
  const trimmed = (prompt ?? "").trim();
  if (!trimmed || !webhooks?.length) return null;
  const lower = trimmed.toLowerCase();
  const candidates = webhooks
    .filter((w) => w.enabled !== false && Boolean(w.triggerPrefix?.trim()))
    .map((w) => ({ id: w.id, prefix: w.triggerPrefix!.trim(), lower: w.triggerPrefix!.trim().toLowerCase() }))
    .sort((a, b) => b.lower.length - a.lower.length);

  for (const c of candidates) {
    if (!lower.startsWith(c.lower)) continue;
    let rest = trimmed.slice(c.prefix.length);
    if (!rest) continue;
    const startsWithSpace = /^\s/.test(rest);
    const startsWithPunct = /^[,:-]/.test(rest);
    const startsWithPeriodSpace = /^\.\s/.test(rest);
    if (!startsWithSpace && !startsWithPunct && !startsWithPeriodSpace) continue;

    rest = rest.replace(/^\s+/, "");
    if (/^[,:-]/.test(rest)) {
      rest = rest.slice(1).replace(/^\s+/, "");
    } else if (/^\.\s/.test(rest)) {
      rest = rest.slice(1).replace(/^\s+/, "");
    }
    const stripped = rest.trim();
    if (!stripped) continue;
    return { webhookId: c.id, prefix: c.prefix, strippedPrompt: stripped };
  }
  return null;
}

function isWindowsPath(path: string): boolean {
  return /^[a-zA-Z]:(?:[\\/]|$)/.test(path) || path.startsWith("\\\\") || path.includes("\\");
}

/** Trim and drop trailing slashes ("/" and drive roots like "C:\" stay intact). */
export function normalizeFolder(path: string | null | undefined): string {
  const t = (path ?? "").trim();
  if (!t) return "";
  if (/^[a-zA-Z]:[\\/]+$/.test(t)) {
    return t.slice(0, 3);
  }
  const stripped = t.replace(/[\\/]+$/, "");
  return stripped || "/";
}

function canonicalFolderForMatch(path: string | null | undefined): string {
  const norm = normalizeFolder(path);
  if (!norm) return "";
  if (isWindowsPath(norm)) {
    let w = norm.replace(/\\/g, "/");
    if (/^[a-zA-Z]:$/.test(w)) {
      w += "/";
    }
    return w.toLowerCase();
  }
  return norm;
}

/** True when `folder` is `bindingPath` or inside it, matching whole path segments. */
export function folderMatches(folder: string | null | undefined, bindingPath: string | null | undefined): boolean {
  const f = canonicalFolderForMatch(folder);
  const b = canonicalFolderForMatch(bindingPath);
  if (!f || !b) return false;
  if (f === b) return true;
  if (b === "/") return f.startsWith("/");
  if (/^[a-z]:\/$/.test(b)) return f.startsWith(b);
  return f.startsWith(`${b}/`);
}

export type RouteReason = "explicit" | "prefix" | "folder-rule" | "default" | "fallback";

export interface ResolvedTarget {
  botId: string;
  reason: RouteReason;
  binding?: AICommandFolderBinding;
  matchedPrefix?: string;
  strippedPrompt?: string;
}

export function resolveCommandTarget({
  folder,
  bindings,
  defaultBotId,
  explicitBotId,
  prompt,
  webhooks,
}: {
  folder?: string | null;
  bindings?: AICommandFolderBinding[] | null;
  defaultBotId?: string | null;
  explicitBotId?: string | null;
  prompt?: string | null;
  webhooks?: Pick<CommandWebhookDTO, "id" | "triggerPrefix" | "enabled">[] | null;
}): ResolvedTarget {
  const explicit = explicitBotId?.trim();
  if (explicit) return { botId: explicit, reason: "explicit" };
  const prefixMatch = matchSpokenPrefix(prompt, webhooks);
  if (prefixMatch) {
    return {
      botId: prefixMatch.webhookId,
      reason: "prefix",
      matchedPrefix: prefixMatch.prefix,
      strippedPrompt: prefixMatch.strippedPrompt,
    };
  }
  let best: AICommandFolderBinding | undefined;
  let bestLen = -1;
  for (const b of bindings ?? []) {
    if (!b.botId?.trim() || !folderMatches(folder, b.folderPath)) continue;
    const len = canonicalFolderForMatch(b.folderPath).length;
    if (!best || len > bestLen) {
      best = b;
      bestLen = len;
    }
  }
  if (best) return { botId: best.botId, reason: "folder-rule", binding: best };
  const def = defaultBotId?.trim();
  if (def) return { botId: def, reason: "default" };
  return { botId: FALLBACK_BOT_ID, reason: "fallback" };
}

export type IdFactory = () => string;

let counter = 0;
export const defaultIdFactory: IdFactory = () =>
  typeof crypto !== "undefined" && "randomUUID" in crypto ? crypto.randomUUID() : `bind-${Date.now().toString(36)}-${(counter++).toString(36)}`;

/** Adds a rule; an existing rule for the same folder is replaced (keeping its id). */
export function addBinding(
  bindings: AICommandFolderBinding[],
  folderPath: string,
  botId: string,
  makeId: IdFactory = defaultIdFactory,
): AICommandFolderBinding[] {
  const folder = normalizeFolder(folderPath);
  if (!folder) return bindings;
  const existing = bindings.find((b) => normalizeFolder(b.folderPath) === folder);
  if (existing) return bindings.map((b) => (b.id === existing.id ? { ...b, folderPath: folder, botId } : b));
  return [...bindings, { id: makeId(), folderPath: folder, botId }];
}

export function updateBinding(
  bindings: AICommandFolderBinding[],
  id: string,
  patch: Partial<Omit<AICommandFolderBinding, "id">>,
): AICommandFolderBinding[] {
  const next = bindings.map((b) =>
    b.id === id ? { ...b, ...patch, ...(patch.folderPath !== undefined ? { folderPath: normalizeFolder(patch.folderPath) } : {}) } : b,
  );
  return validateBindings(next);
}

export function removeBinding(bindings: AICommandFolderBinding[], id: string): AICommandFolderBinding[] {
  return bindings.filter((b) => b.id !== id);
}

/** Drops empty folders and duplicate folders (the first rule for a folder wins). */
export function validateBindings(bindings: AICommandFolderBinding[] | null | undefined): AICommandFolderBinding[] {
  const seen = new Set<string>();
  const out: AICommandFolderBinding[] = [];
  for (const b of bindings ?? []) {
    const folder = normalizeFolder(b.folderPath);
    if (!folder || seen.has(folder)) continue;
    seen.add(folder);
    out.push(folder === b.folderPath ? b : { ...b, folderPath: folder });
  }
  return out;
}

/** "/Users/example/Code/resonant" → { short: "~/Code/resonant", name: "resonant" }. */
export function folderDisplay(path: string | null | undefined): { short: string; name: string } {
  const p = normalizeFolder(path);
  if (!p) return { short: "", name: "" };
  const short = p.replace(/^\/Users\/[^/]+(?=\/|$)/, "~");
  const name =
    short === "~" || short === "/" || /^[a-zA-Z]:[\\/]$/.test(short)
      ? short
      : short.split(/[/\\]/).filter(Boolean).pop() ?? short;
  return { short, name };
}

/** Human name for a bot id when only the id is known. */
export const BOT_NAMES: Record<string, string> = {
  "claude-code": "Claude Code",
  "claude-desktop": "Claude Desktop",
  openclaw: "OpenClaw",
  grokbot: "GrokBot",
  cursor: "Cursor",
  codex: "Codex",
  chatgpt: "ChatGPT",
  zed: "Zed",
  perplexity: "Perplexity",
  raycast: "Raycast",
  warp: "Warp",
  vscode: "VS Code",
  rex: "Rex",
};

/** The bot a command went to: Swift stores its id in bundleId and its name in appName. */
export function commandBot(
  it: Pick<FeedItem, "bundleId" | "appName">,
  targets?: Pick<CommandTarget, "id" | "name">[],
): { id: string; name: string } {
  const byName = Object.entries(BOT_NAMES).find(([, n]) => n.toLowerCase() === (it.appName ?? "").trim().toLowerCase())?.[0];
  const knownId = it.bundleId && BOT_NAMES[it.bundleId] ? it.bundleId : null;
  const knownWebhook = it.bundleId && (it.bundleId.startsWith("webhook-") || targets?.some((t) => t.id === it.bundleId))
    ? it.bundleId
    : null;
  const id = knownId ?? knownWebhook ?? byName ?? it.bundleId ?? FALLBACK_BOT_ID;
  const targetName = targets?.find((t) => t.id === id)?.name;
  return { id, name: it.appName || targetName || BOT_NAMES[id] || id };
}

export interface CommandConnectionSummary {
  targetId: string;
  name: string;
  kind: CommandTargetKind;
  preset: CommandWebhookPreset | null;
  detail: string | null;
  status: "ok" | "warn" | "neutral";
  statusNote: string | null;
  extraCount: number;
  extraWebhookNames: string[];
  folderRuleCount: number;
  defaultFolderShort: string | null;
}

/** Summarizes the active default Command Mode destination, status, and extra routes for Home UI. */
export function describeCommandConnection({
  defaultBotId,
  defaultFolder,
  bindings,
  targets,
  webhooks,
}: {
  defaultBotId?: string | null;
  defaultFolder?: string | null;
  bindings?: AICommandFolderBinding[] | null;
  targets?: CommandTarget[] | null;
  webhooks?: CommandWebhookDTO[] | null;
}): CommandConnectionSummary {
  const targetId = defaultBotId?.trim() || FALLBACK_BOT_ID;
  const webhook = webhooks?.find((w) => w.id === targetId) ?? null;
  const target = targets?.find((t) => t.id === targetId) ?? null;
  const defaultFolderShort = defaultFolder ? folderDisplay(defaultFolder).short || null : null;

  let kind: CommandTargetKind;
  let name: string;
  let preset: CommandWebhookPreset | null;
  let detail: string | null;
  let status: "ok" | "warn" | "neutral";
  let statusNote: string | null;

  if (webhook || target?.kind === "webhook" || targetId.startsWith("webhook-")) {
    kind = "webhook";
    if (!webhook && !target) {
      name = "Webhook";
      preset = null;
      detail = null;
      if (Array.isArray(webhooks)) {
        status = "warn";
        statusNote = "Not configured";
      } else {
        status = "neutral";
        statusNote = null;
      }
    } else {
      name = webhook?.name?.trim() || target?.name?.trim() || "Webhook";
      preset = webhook?.preset ?? target?.preset ?? null;
      const host = (webhook?.host ?? target?.host)?.trim() || null;
      const enabled = webhook ? webhook.enabled : target?.enabled !== false;
      const needsKey = webhook ? (webhook.authMode !== "none" && !webhook.hasSecret) : false;
      detail = host;
      if (!enabled) {
        status = "warn";
        statusNote = "Paused";
      } else if (needsKey) {
        status = "warn";
        statusNote = "Key missing";
      } else {
        status = "ok";
        statusNote = null;
      }
    }
  } else {
    kind = "local";
    name = target?.name?.trim() || BOT_NAMES[targetId] || targetId;
    preset = null;
    if (target) {
      status = target.installed ? "ok" : "warn";
      statusNote = target.installed ? null : "Not installed";
    } else {
      status = "neutral";
      statusNote = null;
    }
    detail = defaultFolderShort;
  }

  const extraWebhooks = (webhooks ?? []).filter((w) => w.id !== targetId && w.enabled !== false);
  const extraWebhookNames = extraWebhooks.map((w) => w.name);
  const validBindings = validateBindings(bindings);
  const folderRuleCount = validBindings.length;
  const extraTargetIds = new Set<string>([
    ...extraWebhooks.map((w) => w.id),
    ...validBindings.map((b) => b.botId.trim()).filter((id) => id && id !== targetId),
  ]);

  return {
    targetId,
    name,
    kind,
    preset,
    detail,
    status,
    statusNote,
    extraCount: extraTargetIds.size,
    extraWebhookNames,
    folderRuleCount,
    defaultFolderShort,
  };
}

/** Formats the instant tooltip for the Commands sidebar navigation item. */
export function commandSidebarTooltip(conn: CommandConnectionSummary): string {
  const suffix = conn.statusNote ? ` (${conn.statusNote})` : conn.detail ? ` (${conn.detail})` : "";
  return `Connected to ${conn.name}${suffix}`;
}

export const COMMAND_REPLY_MODE_OPTIONS: { value: CommandReplyMode; label: string; hint: string }[] = [
  { value: "adaptive", label: "Smart (pill for short, card + open for long)", hint: "Shows short replies in the pill and offers to open Resonant for long ones." },
  { value: "pill", label: "Always in floating pill", hint: "Keep replies in the non-activating pill without switching focus." },
  { value: "openApp", label: "Open Resonant when reply arrives", hint: "Bring Resonant forward to show the reply automatically." },
];

export function inferWebhookPresetFromUrl(raw: string): CommandWebhookPreset | null {
  const checked = validateWebhookUrl(raw);
  if (!checked.ok) return null;
  try {
    const parsed = new URL(raw.trim());
    const host = parsed.hostname.toLowerCase();
    const path = parsed.pathname.toLowerCase();
    if (((host === "api2.cursor.sh" || host.endsWith(".cursor.sh")) && path.startsWith("/automations/webhook"))
      || host === "hooks.grok.com"
      || host.endsWith(".grok.com")) {
      return "grokbot";
    }
    if (checked.isLocalhost && (path.includes("/hooks/agent") || parsed.port === "18789")) {
      return "openclaw";
    }
  } catch {
    return null;
  }
  return null;
}

export function buildAgentSetupInstructions({
  preset,
  callbackUrl,
  deepLinkUrl,
  compact = false,
}: {
  preset: CommandWebhookPreset;
  callbackUrl: string;
  deepLinkUrl: string;
  compact?: boolean;
}): string {
  const info = WEBHOOK_PRESETS.find((p) => p.id === preset) ?? WEBHOOK_PRESETS[0];
  const payloadKey = info.defaultPayloadFormat === "message"
    ? '{"message": "..."}'
    : info.defaultPayloadFormat === "envelope"
      ? '{"event":"command.triggered","text":"...","callback":{"url":"...","token":"..."}}'
      : '{"text": "..."}';

  if (preset === "grokbot") {
    const encodedName = encodeURIComponent(info.defaultName);
    if (compact) {
      // Kept <= 920 chars so GrokBot deep links (`grokbot://app/v1/prompt?text=...`) never truncate.
      const line = [
        `Connect this GrokBot webhook to Resonant.`,
        `Resonant POSTs JSON {"text":"..."} with Bearer auth and treats HTTP 200 as delivered (no streaming or reply body needed).`,
        `Do not include the webhook key in chat or the link.`,
        `Reply with 2 short steps: (1) tell me to copy my Webhook key from the Webhook key field first, then (2) give me this link to reopen Resonant: ${deepLinkUrl}&url=<encoded_webhook_url>&name=${encodedName} (or if custom links aren't clickable: ${callbackUrl}?url=<encoded_webhook_url>&preset=grokbot&name=${encodedName}).`,
      ].join(" ");
      return line.length <= 920 ? line : line.slice(0, 917) + "...";
    }

    return [
      `Connect GrokBot to Resonant Command Mode:`,
      ``,
      `1. Outbound trigger from Resonant`,
      `   - Resonant sends HTTP POST JSON {"text": "..."} with Authorization: Bearer <key> to your webhook URL.`,
      `   - HTTP 200 is treated as delivered (no streaming or reply body is expected).`,
      ``,
      `2. Finish setup & reopen Resonant`,
      `   - Never put the webhook key in chat or inside the link.`,
      `   - Reply with 2 short steps:`,
      `     1) Tell me to copy the Webhook key from the Webhook key field first.`,
      `     2) Give me this clickable link to reopen Resonant:`,
      `        ${deepLinkUrl}&url=<URL-encoded webhook URL>&name=${encodedName}`,
      `        or if custom-scheme links aren't clickable:`,
      `        ${callbackUrl}?url=<URL-encoded webhook URL>&preset=grokbot&name=${encodedName}`,
    ].join("\n");
  }

  if (compact) {
    // Kept <= 920 chars so GrokBot deep links (`grokbot://app/v1/prompt?text=...`) never truncate.
    const line = [
      `Connect this ${info.label} webhook to Resonant Command Mode.`,
      `Resonant POSTs JSON ${payloadKey} with auth.`,
      `Stream SSE/NDJSON {"type":"step","text":"<note>"} then {"type":"done","text":"<reply>"} (or JSON {"reply":"..."}),`,
      preset === "openclaw"
        ? `or POST updates to X-Resonant-Callback-Url with Bearer X-Resonant-Callback-Token.`
        : `for live pill notes.`,
      `To finish & reopen Resonant: POST ${callbackUrl} JSON {"name":"${info.defaultName}","preset":"${preset}","url":"<webhook_url>","authMode":"${info.defaultAuthMode}","secret":"<key>","payloadFormat":"${info.defaultPayloadFormat}"};`,
      `or give me this link: ${deepLinkUrl}&url=<encoded_webhook_url>&name=${encodeURIComponent(info.defaultName)}&auth=${info.defaultAuthMode}`,
    ].join(" ");
    return line.length <= 920 ? line : line.slice(0, 917) + "...";
  }

  return [
    `Connect ${info.label} to Resonant Command Mode:`,
    ``,
    `1. Outbound trigger from Resonant`,
    `   - Resonant sends HTTP POST JSON ${payloadKey} to your webhook URL.`,
    ``,
    `2. Live status notes & replies (optional, recommended)`,
    `   - Stream SSE (text/event-stream) or NDJSON frames from your webhook response:`,
    `     {"type": "step", "text": "Short progress note..."}`,
    `     {"type": "done", "text": "Final reply"}`,
    `   - Or return a single JSON object {"reply": "..."}.`,
    `   - For local async agents, Resonant also passes X-Resonant-Callback-Url and X-Resonant-Callback-Token headers on each run so you can POST step/done events there.`,
    ``,
    `3. Finish setup & reopen Resonant`,
    `   - If you can make an HTTP request, POST this local pairing URL with JSON:`,
    `     POST ${callbackUrl}`,
    `     {`,
    `       "name": "${info.defaultName}",`,
    `       "preset": "${preset}",`,
    `       "url": "<your https:// or http://localhost webhook URL>",`,
    `       "authMode": "${info.defaultAuthMode}",`,
    `       "secret": "<webhook bearer token or key, if required>",`,
    `       "payloadFormat": "${info.defaultPayloadFormat}"`,
    `     }`,
    `   - Otherwise (chat-only agents), return a clickable link that reopens Resonant:`,
    `     ${deepLinkUrl}&url=<URL-encoded webhook URL>&name=${encodeURIComponent(info.defaultName)}&auth=${info.defaultAuthMode}`,
    `     or if custom-scheme links are stripped by the chat UI:`,
    `     ${callbackUrl}?url=<URL-encoded webhook URL>&name=${encodeURIComponent(info.defaultName)}&auth=${info.defaultAuthMode}`,
    `     (plus the webhook key separately so the user can paste it safely).`,
  ].join("\n");
}

export interface ParsedSetupSnippet {
  name?: string;
  preset?: CommandWebhookPreset;
  url: string;
  authMode?: CommandWebhookAuthMode;
  authHeaderName?: string;
  signaturePrefix?: string;
  payloadFormat?: CommandWebhookPayloadFormat;
  triggerPrefix?: string;
  includeContext?: boolean;
  secret?: string;
}

const VALID_PRESETS = new Set<CommandWebhookPreset>(["grokbot", "openclaw", "agent-thread", "custom"]);
const VALID_AUTH_MODES = new Set<CommandWebhookAuthMode>(["none", "bearer", "header", "hmac"]);
const VALID_PAYLOAD_FORMATS = new Set<CommandWebhookPayloadFormat>(["text", "message", "prompt", "content", "envelope"]);

function withInferredPresetDefaults(snippet: ParsedSetupSnippet): ParsedSetupSnippet {
  const inferred = snippet.preset ?? inferWebhookPresetFromUrl(snippet.url);
  if (!inferred) return snippet;
  const info = WEBHOOK_PRESETS.find((p) => p.id === inferred);
  return {
    ...snippet,
    preset: snippet.preset ?? inferred,
    ...(info && !snippet.name ? { name: info.defaultName } : {}),
    ...(info && !snippet.authMode ? { authMode: info.defaultAuthMode } : {}),
    ...(info && !snippet.payloadFormat ? { payloadFormat: info.defaultPayloadFormat } : {}),
  };
}

function isResonantConnectLink(parsed: URL): boolean {
  const proto = parsed.protocol.toLowerCase();
  const host = parsed.hostname.toLowerCase();
  const path = parsed.pathname.replace(/\/+$/, "").toLowerCase();
  if (["resonant:", "resonantmac:", "resonant-dev:", "resonantmac-dev:"].includes(proto)) {
    return host === "commands" && path === "/connect";
  }
  if (proto === "https:" && (host === "www.onresonant.com" || host === "onresonant.com")) {
    return path === "/connect";
  }
  if (proto === "http:" && isLoopbackHostname(host) && path.startsWith("/pairing/")) {
    return true;
  }
  return false;
}

function parseConnectLink(raw: string): ParsedSetupSnippet | null {
  let parsed: URL;
  try {
    parsed = new URL(raw.trim());
  } catch {
    return null;
  }
  if (!isResonantConnectLink(parsed)) return null;

  const q = new URLSearchParams(parsed.search);
  if (parsed.hash && parsed.hash.length > 1) {
    const frag = new URLSearchParams(parsed.hash.slice(1));
    frag.forEach((v, k) => {
      if (!q.has(k)) q.set(k, v);
    });
  }

  const rawUrl = (q.get("url") ?? q.get("webhookUrl") ?? q.get("webhook_url") ?? q.get("endpoint") ?? "").trim();
  if (!rawUrl || !validateWebhookUrl(rawUrl).ok) return null;

  // Never accept secrets from URL query parameters.
  const out: ParsedSetupSnippet = { url: rawUrl };
  const name = q.get("name")?.trim();
  if (name) out.name = name;
  const preset = q.get("preset")?.trim();
  if (preset && VALID_PRESETS.has(preset as CommandWebhookPreset)) {
    out.preset = preset as CommandWebhookPreset;
  }
  const auth = (q.get("authMode") ?? q.get("auth"))?.trim();
  if (auth && VALID_AUTH_MODES.has(auth as CommandWebhookAuthMode)) {
    out.authMode = auth as CommandWebhookAuthMode;
  }
  const authHeaderName = q.get("authHeaderName")?.trim();
  if (authHeaderName) out.authHeaderName = authHeaderName;
  const sigPrefix = q.get("signaturePrefix");
  if (sigPrefix !== null) out.signaturePrefix = sigPrefix;
  const fmt = (q.get("payloadFormat") ?? q.get("payload"))?.trim();
  if (fmt && VALID_PAYLOAD_FORMATS.has(fmt as CommandWebhookPayloadFormat)) {
    out.payloadFormat = fmt as CommandWebhookPayloadFormat;
  }
  const prefix = (q.get("triggerPrefix") ?? q.get("prefix"))?.trim();
  if (prefix) out.triggerPrefix = prefix;
  const incCtx = q.get("includeContext")?.trim().toLowerCase();
  if (incCtx === "true" || incCtx === "false") out.includeContext = incCtx === "true";

  return withInferredPresetDefaults(out);
}

function parseCurlSnippet(raw: string): ParsedSetupSnippet | null {
  if (!/\bcurl\b/i.test(raw)) return null;
  const normalized = raw.replace(/\\\r?\n/g, " ");
  const urls = normalized.match(/https?:\/\/[^\s'"`<>)]+/gi) ?? [];
  const validUrl = urls
    .map((u) => u.replace(/[.,;)\]]+$/, ""))
    .find((u) => {
      try {
        const parsed = new URL(u);
        return !isResonantConnectLink(parsed) && validateWebhookUrl(u).ok;
      } catch {
        return false;
      }
    });
  if (!validUrl) return null;

  const out: ParsedSetupSnippet = { url: validUrl };
  const headerMatches = normalized.matchAll(/(?:-H|--header)\s+(?:"([^"]+)"|'([^']+)')/gi);
  for (const m of headerMatches) {
    const hdr = (m[1] ?? m[2] ?? "").trim();
    const colonIdx = hdr.indexOf(":");
    if (colonIdx <= 0) continue;
    const hName = hdr.slice(0, colonIdx).trim();
    const hVal = hdr.slice(colonIdx + 1).trim();
    const lowerName = hName.toLowerCase();
    if (lowerName === "authorization") {
      const bearer = hVal.match(/^Bearer\s+(.+)$/i);
      if (bearer && bearer[1]?.trim()) {
        out.authMode = "bearer";
        out.secret = bearer[1].trim();
      }
    } else if (!["content-type", "accept", "user-agent", "host"].includes(lowerName) && hVal && !out.secret) {
      out.authMode = "header";
      out.authHeaderName = hName;
      out.secret = hVal;
    }
  }

  const dataMatch = normalized.match(/(?:-d|--data|--data-raw|--data-binary)\s+(?:'([^']+)'|"([^"]+)")/i);
  const dataBody = (dataMatch?.[1] ?? dataMatch?.[2] ?? "").trim();
  if (dataBody.startsWith("{")) {
    try {
      const bodyObj = JSON.parse(dataBody) as Record<string, unknown>;
      if (bodyObj.event === "command.triggered") out.payloadFormat = "envelope";
      else if (typeof bodyObj.message === "string") out.payloadFormat = "message";
      else if (typeof bodyObj.prompt === "string") out.payloadFormat = "prompt";
      else if (typeof bodyObj.content === "string") out.payloadFormat = "content";
      else if (typeof bodyObj.text === "string") out.payloadFormat = "text";
    } catch {
      // Ignore partial placeholder JSON in curl snippets
    }
  }

  return withInferredPresetDefaults(out);
}

/** Parses a pasted JSON block, connect link, curl command, or HTTPS webhook URL from an agent chat response. */
export function parseManualSetupSnippet(raw: string): ParsedSetupSnippet | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;

  const directConnect = parseConnectLink(trimmed);
  if (directConnect) return directConnect;

  // Accept bare URL directly
  if (/^https?:\/\//i.test(trimmed) && !trimmed.includes("\n") && !trimmed.includes(" ")) {
    const checked = validateWebhookUrl(trimmed);
    return checked.ok ? withInferredPresetDefaults({ url: trimmed }) : null;
  }

  const curlParsed = parseCurlSnippet(trimmed);
  if (curlParsed) return curlParsed;

  // Strip optional markdown ```json fences
  const unwrapped = trimmed
    .replace(/^```(?:json|JSON)?\s*/m, "")
    .replace(/```\s*$/m, "")
    .trim();

  const jsonStart = unwrapped.indexOf("{");
  const jsonEnd = unwrapped.lastIndexOf("}");
  if (jsonStart >= 0 && jsonEnd > jsonStart) {
    try {
      const obj = JSON.parse(unwrapped.slice(jsonStart, jsonEnd + 1)) as Record<string, unknown>;
      const rawUrl = typeof obj.url === "string"
        ? obj.url.trim()
        : typeof obj.webhookUrl === "string"
          ? obj.webhookUrl.trim()
          : "";
      if (rawUrl && validateWebhookUrl(rawUrl).ok) {
        const out: ParsedSetupSnippet = { url: rawUrl };
        if (typeof obj.name === "string" && obj.name.trim()) out.name = obj.name.trim();
        if (typeof obj.preset === "string" && VALID_PRESETS.has(obj.preset as CommandWebhookPreset)) {
          out.preset = obj.preset as CommandWebhookPreset;
        }
        const rawAuth = typeof obj.authMode === "string" ? obj.authMode : typeof obj.auth === "string" ? obj.auth : undefined;
        if (rawAuth && VALID_AUTH_MODES.has(rawAuth as CommandWebhookAuthMode)) {
          out.authMode = rawAuth as CommandWebhookAuthMode;
        }
        if (typeof obj.authHeaderName === "string" && obj.authHeaderName.trim()) {
          out.authHeaderName = obj.authHeaderName.trim();
        }
        if (typeof obj.signaturePrefix === "string") {
          out.signaturePrefix = obj.signaturePrefix;
        }
        const rawFmt = typeof obj.payloadFormat === "string"
          ? obj.payloadFormat
          : typeof obj.payload === "string"
            ? obj.payload
            : undefined;
        if (rawFmt && VALID_PAYLOAD_FORMATS.has(rawFmt as CommandWebhookPayloadFormat)) {
          out.payloadFormat = rawFmt as CommandWebhookPayloadFormat;
        }
        if (typeof obj.triggerPrefix === "string" && obj.triggerPrefix.trim()) {
          out.triggerPrefix = obj.triggerPrefix.trim();
        }
        if (typeof obj.includeContext === "boolean") {
          out.includeContext = obj.includeContext;
        }
        const rawSecret = typeof obj.secret === "string"
          ? obj.secret
          : typeof obj.token === "string"
            ? obj.token
            : typeof obj.key === "string"
              ? obj.key
              : undefined;
        if (rawSecret && rawSecret.trim()) out.secret = rawSecret.trim();
        return withInferredPresetDefaults(out);
      }
    } catch {
      // Fall through to URL scan across multi-line prose
    }
  }

  // Scan multi-line chat snippets for a connect link first, then a webhook URL
  const candidateTokens = trimmed.match(/(?:resonant(?:mac)?(?:-dev)?:\/\/[^\s<>'")]+|https?:\/\/[^\s<>'")]+)/gi) ?? [];
  const cleanedTokens = candidateTokens.map((t) => t.replace(/[.,;)\]]+$/, ""));
  for (const tok of cleanedTokens) {
    const connect = parseConnectLink(tok);
    if (connect) return connect;
  }
  for (const tok of cleanedTokens) {
    if (validateWebhookUrl(tok).ok) {
      try {
        if (isResonantConnectLink(new URL(tok))) continue;
      } catch {
        continue;
      }
      return withInferredPresetDefaults({ url: tok });
    }
  }
  return null;
}
