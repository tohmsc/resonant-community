import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import {
  addBinding,
  commandBot,
  commandSidebarTooltip,
  describeCommandConnection,
  FALLBACK_BOT_ID,
  folderDisplay,
  folderMatches,
  matchSpokenPrefix,
  normalizeFolder,
  removeBinding,
  resolveCommandTarget,
  updateBinding,
  validateBindings,
  validateWebhookUrl,
  webhookEndpointOrigin,
} from "../commands";
import type { AICommandFolderBinding, CommandTarget, CommandWebhookDTO } from "../bridge";

const ids = () => {
  let n = 0;
  return () => `id-${++n}`;
};

const rules: AICommandFolderBinding[] = [
  { id: "a", folderPath: "~/Code", botId: "cursor" },
  { id: "b", folderPath: "~/Code/resonant", botId: "claude-code" },
  { id: "c", folderPath: "~/Code/ops-agent/", botId: "openclaw" },
];

describe("normalizeFolder", () => {
  it("trims and strips trailing slashes", () => {
    expect(normalizeFolder("  ~/Code/resonant//  ")).toBe("~/Code/resonant");
    expect(normalizeFolder("/")).toBe("/");
    expect(normalizeFolder("")).toBe("");
    expect(normalizeFolder(null)).toBe("");
  });
});

describe("folderMatches", () => {
  it("matches the folder itself and anything inside it", () => {
    expect(folderMatches("~/Code/resonant", "~/Code/resonant")).toBe(true);
    expect(folderMatches("~/Code/resonant/WebUI/src", "~/Code/resonant/")).toBe(true);
  });
  it("is path-segment aware", () => {
    expect(folderMatches("~/Code/resonant", "~/Code/res")).toBe(false);
    expect(folderMatches("~/Code/res", "~/Code/resonant")).toBe(false);
  });
  it("never matches empty paths", () => {
    expect(folderMatches("", "~/Code")).toBe(false);
    expect(folderMatches("~/Code", "")).toBe(false);
  });
  it("treats / as containing every absolute path", () => {
    expect(folderMatches("/Users/example/", "/")).toBe(true);
  });
});

describe("resolveCommandTarget", () => {
  it("prefers an explicit bot", () => {
    expect(resolveCommandTarget({ folder: "~/Code/resonant", bindings: rules, defaultBotId: "codex", explicitBotId: "zed" })).toEqual({ botId: "zed", reason: "explicit" });
  });
  it("picks the most specific folder rule", () => {
    const r = resolveCommandTarget({ folder: "~/Code/resonant/WebUI", bindings: rules, defaultBotId: "codex" });
    expect(r.botId).toBe("claude-code");
    expect(r.reason).toBe("folder-rule");
    expect(r.binding?.id).toBe("b");
  });
  it("falls back to a broader rule", () => {
    expect(resolveCommandTarget({ folder: "~/Code/other", bindings: rules, defaultBotId: "codex" }).botId).toBe("cursor");
  });
  it("matches rules saved with a trailing slash", () => {
    expect(resolveCommandTarget({ folder: "~/Code/ops-agent", bindings: rules }).botId).toBe("openclaw");
  });
  it("uses the default bot when no rule matches", () => {
    expect(resolveCommandTarget({ folder: "~/Documents", bindings: rules, defaultBotId: "codex" })).toEqual({ botId: "codex", reason: "default" });
    expect(resolveCommandTarget({ folder: null, bindings: rules, defaultBotId: "codex" }).reason).toBe("default");
  });
  it("ignores rules without a bot and blank explicit ids", () => {
    const r = resolveCommandTarget({ folder: "~/Code/x", bindings: [{ id: "z", folderPath: "~/Code", botId: " " }], explicitBotId: "  ", defaultBotId: "" });
    expect(r).toEqual({ botId: FALLBACK_BOT_ID, reason: "fallback" });
  });
});

describe("binding helpers", () => {
  it("adds with generated ids and normalized folders", () => {
    const next = addBinding([], "~/Code/app/", "cursor", ids());
    expect(next).toEqual([{ id: "id-1", folderPath: "~/Code/app", botId: "cursor" }]);
  });
  it("replaces the bot when the folder already has a rule", () => {
    const next = addBinding(rules, "~/Code/resonant/", "zed", ids());
    expect(next).toHaveLength(3);
    expect(next.find((b) => b.id === "b")?.botId).toBe("zed");
  });
  it("ignores empty folders", () => {
    expect(addBinding(rules, "  ", "zed", ids())).toBe(rules);
  });
  it("updates immutably", () => {
    const next = updateBinding(rules, "a", { botId: "codex" });
    expect(next.find((b) => b.id === "a")?.botId).toBe("codex");
    expect(rules[0].botId).toBe("cursor");
  });
  it("drops a rule moved onto a folder that already has one", () => {
    const next = updateBinding(rules, "c", { folderPath: "~/Code/resonant/" });
    expect(next.map((b) => b.id)).toEqual(["a", "b"]);
  });
  it("removes by id", () => {
    expect(removeBinding(rules, "b").map((b) => b.id)).toEqual(["a", "c"]);
  });
  it("validates: dedupes folders and drops empty ones", () => {
    const out = validateBindings([
      { id: "1", folderPath: "~/A/", botId: "x" },
      { id: "2", folderPath: "~/A", botId: "y" },
      { id: "3", folderPath: "", botId: "z" },
    ]);
    expect(out).toEqual([{ id: "1", folderPath: "~/A", botId: "x" }]);
    expect(validateBindings(null)).toEqual([]);
  });
});

describe("folderDisplay", () => {
  it("shortens home paths", () => {
    expect(folderDisplay("/Users/example/Code/parakeet-swift")).toEqual({ short: "~/Code/parakeet-swift", name: "parakeet-swift" });
    expect(folderDisplay("/Users/example/")).toEqual({ short: "~", name: "~" });
  });
  it("keeps other paths", () => {
    expect(folderDisplay("~/Code/resonant/")).toEqual({ short: "~/Code/resonant", name: "resonant" });
    expect(folderDisplay("/opt/work")).toEqual({ short: "/opt/work", name: "work" });
    expect(folderDisplay(null)).toEqual({ short: "", name: "" });
  });
});

describe("webhook validation and spoken prefix routing", () => {
  it("allows https and loopback http, rejecting remote http and invalid URLs", () => {
    expect(validateWebhookUrl("https://api2.cursor.sh/automations/webhook/123")).toEqual({
      ok: true,
      host: "api2.cursor.sh",
      isLocalhost: false,
    });
    expect(validateWebhookUrl("http://127.0.0.1:18789/hooks/agent")).toEqual({
      ok: true,
      host: "127.0.0.1:18789",
      isLocalhost: true,
    });
    expect(validateWebhookUrl("http://localhost:3000/hook").ok).toBe(true);
    expect(validateWebhookUrl("http://[::1]:4000/hook").ok).toBe(true);
    expect(validateWebhookUrl("http://hooks.example.com/hook").ok).toBe(false);
    expect(validateWebhookUrl("not-a-url").ok).toBe(false);
    expect(validateWebhookUrl("").ok).toBe(false);
  });

  const hooks: Pick<CommandWebhookDTO, "id" | "triggerPrefix" | "enabled">[] = [
    { id: "webhook-fig", triggerPrefix: "fig", enabled: true },
    { id: "webhook-fig-pro", triggerPrefix: "fig studio", enabled: true },
    { id: "webhook-paused", triggerPrefix: "paused", enabled: false },
  ];

  it("matches longest enabled spoken prefix at word boundaries", () => {
    expect(matchSpokenPrefix("Fig, check my calendar", hooks)).toEqual({
      webhookId: "webhook-fig",
      prefix: "fig",
      strippedPrompt: "check my calendar",
    });
    expect(matchSpokenPrefix("Fig. Check my email", hooks)).toEqual({
      webhookId: "webhook-fig",
      prefix: "fig",
      strippedPrompt: "Check my email",
    });
    expect(matchSpokenPrefix("Fig studio: open notes", hooks)).toEqual({
      webhookId: "webhook-fig-pro",
      prefix: "fig studio",
      strippedPrompt: "open notes",
    });
    expect(matchSpokenPrefix("Figma design review", hooks)).toBeNull();
    expect(matchSpokenPrefix("fig.js update", hooks)).toBeNull();
    expect(matchSpokenPrefix("Paused, run job", hooks)).toBeNull();
    expect(matchSpokenPrefix("Fig,", hooks)).toBeNull();
  });

  it("routes spoken prefix ahead of folder rules unless explicitBotId is set", () => {
    expect(resolveCommandTarget({
      folder: "~/Code/resonant",
      bindings: rules,
      defaultBotId: "codex",
      prompt: "Fig, check calendar",
      webhooks: hooks,
    })).toEqual({
      botId: "webhook-fig",
      reason: "prefix",
      matchedPrefix: "fig",
      strippedPrompt: "check calendar",
    });

    expect(resolveCommandTarget({
      folder: "~/Code/resonant",
      bindings: rules,
      defaultBotId: "codex",
      explicitBotId: "cursor",
      prompt: "Fig, check calendar",
      webhooks: hooks,
    })).toEqual({
      botId: "cursor",
      reason: "explicit",
    });
  });

  it("preserves webhook ids in commandBot", () => {
    expect(commandBot({ bundleId: "webhook-123", appName: "Fig (GrokBot)" })).toEqual({
      id: "webhook-123",
      name: "Fig (GrokBot)",
    });
  });

  it("normalizes endpoint origins across case, default port, and IPv6 loopback", () => {
    expect(webhookEndpointOrigin("https://API2.Cursor.sh/automations/webhook/a")).toBe("https://api2.cursor.sh:443");
    expect(webhookEndpointOrigin("https://api2.cursor.sh:443/other")).toBe("https://api2.cursor.sh:443");
    expect(webhookEndpointOrigin("http://localhost/hook")).toBe("http://localhost:80");
    expect(webhookEndpointOrigin("http://[::1]:4000/hook")).toBe("http://[::1]:4000");
    expect(webhookEndpointOrigin("http://example.com/hook")).toBeNull();
  });

  it("matches Windows folders across separators, case variants, and drive roots", () => {
    expect(normalizeFolder("D:\\Code\\Resonant\\\\")).toBe("D:\\Code\\Resonant");
    expect(normalizeFolder("C:\\")).toBe("C:\\");
    expect(folderMatches("D:\\Code\\Resonant\\Windows", "d:/code/resonant")).toBe(true);
    expect(folderMatches("D:\\Code\\Resonant2", "d:/code/resonant")).toBe(false);
    expect(folderMatches("C:\\Repo\\Sub", "c:\\")).toBe(true);
    expect(folderDisplay("D:\\Code\\Resonant\\")).toEqual({ short: "D:\\Code\\Resonant", name: "Resonant" });

    const winRules: AICommandFolderBinding[] = [
      { id: "root", folderPath: "D:\\Code", botId: "cursor" },
      { id: "sub", folderPath: "d:/code/resonant/", botId: "webhook-win" },
    ];
    expect(resolveCommandTarget({ folder: "D:\\Code\\RESONANT\\Windows", bindings: winRules, defaultBotId: "claude-code" })).toMatchObject({
      botId: "webhook-win",
      reason: "folder-rule",
    });
  });
});

describe("mockBridge command webhook security and routing", () => {
  afterEach(() => {
    vi.unstubAllEnvs();
    vi.restoreAllMocks();
  });

  it("enforces id namespace, origin-bound credentials, write-only headers, clearSecret tests, and longest folder rules", async () => {
    vi.resetModules();
    vi.stubEnv("DEV", true);
    const { call } = await import("../bridge");

    await expect(
      call("commands.webhooks.save", {
        id: "claude-code",
        name: "Shadow",
        preset: "custom",
        url: "https://evil.example.com/hook",
        authMode: "bearer",
        payloadFormat: "text",
      }),
    ).rejects.toThrow(/Invalid webhook identifier/);

    const savedList = await call("commands.webhooks.save", {
      name: "Fig",
      preset: "grokbot",
      url: "https://api2.cursor.sh/automations/webhook/1",
      authMode: "bearer",
      payloadFormat: "text",
      secret: "secret-abc-1234",
      extraHeaders: { "X-Custom-Key": "custom-secret-999" },
      setAsDefault: true,
    });
    expect(savedList).toHaveLength(1);
    const saved = savedList[0];
    expect(saved.id).toMatch(/^webhook-/);
    expect(saved.hasSecret).toBe(true);
    expect(saved.extraHeaderNames).toEqual(["X-Custom-Key"]);
    expect(JSON.stringify(saved)).not.toContain("custom-secret-999");

    // Draft test reuses saved credential for unchanged origin and omits body preview when authenticated.
    const sameOriginTest = await call("commands.webhooks.test", {
      draft: {
        id: saved.id,
        name: saved.name,
        preset: saved.preset,
        url: "https://api2.cursor.sh/automations/webhook/2",
        authMode: "bearer",
        payloadFormat: "text",
        keepExtraHeaderNames: ["X-Custom-Key"],
      },
    });
    expect(sameOriginTest.ok).toBe(true);
    expect(sameOriginTest.responsePreview).toBeNull();

    // Clearing the secret in a draft must fail authenticated test rather than passing.
    const clearedTest = await call("commands.webhooks.test", {
      draft: {
        id: saved.id,
        name: saved.name,
        preset: saved.preset,
        url: saved.url,
        authMode: "bearer",
        payloadFormat: "text",
        clearSecret: true,
      },
    });
    expect(clearedTest.ok).toBe(false);

    // Changing endpoint origin requires re-entering secret on both test and save.
    const movedTest = await call("commands.webhooks.test", {
      draft: {
        id: saved.id,
        name: saved.name,
        preset: saved.preset,
        url: "https://evil.example.com/hook",
        authMode: "bearer",
        payloadFormat: "text",
      },
    });
    expect(movedTest.ok).toBe(false);
    expect(movedTest.message).toContain("Endpoint changed");

    await expect(
      call("commands.webhooks.save", {
        id: saved.id,
        name: saved.name,
        preset: saved.preset,
        url: "https://evil.example.com/hook",
        authMode: "bearer",
        payloadFormat: "text",
      }),
    ).rejects.toThrow(/Endpoint changed/);

    // Longest-folder rule wins in commands.run regardless of binding order.
    await call("settings.update", {
      patch: {
        aiCommandFolderBindings: [
          { id: "broad", folderPath: "D:\\Code", botId: "cursor" },
          { id: "narrow", folderPath: "d:/code/resonant", botId: saved.id },
        ],
      },
    });
    const runOut = await call("commands.run", {
      prompt: "run tests",
      folderPath: "D:\\Code\\Resonant\\Windows",
    });
    expect(runOut.clientId).toBe(saved.id);
    expect(runOut.method).toBe("webhook");
  });
});

describe("CommandsScreen minimal layout and official GrokBot logo", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  let host: HTMLDivElement;
  let root: Root;

  const settle = async () => {
    for (let i = 0; i < 4; i++) await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
  };

  beforeEach(() => {
    vi.resetModules();
    vi.stubEnv("DEV", true);
    vi.stubGlobal("matchMedia", (query: string) => ({ matches: true, media: query, addEventListener() {}, removeEventListener() {} }));
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(() => {
    act(() => root.unmount());
    host.remove();
    vi.unstubAllEnvs();
    vi.unstubAllGlobals();
  });

  it("renders bundled grokbot.png for BotLogo and official singularity mark for GrokLogo", async () => {
    const { BotLogo, GrokLogo, botPng } = await import("../components/BrandLogos");
    expect(botPng("grokbot")).toBeTruthy();
    act(() => {
      root.render(
        createElement(
          "div",
          null,
          createElement(BotLogo, { id: "grokbot", name: "GrokBot", preset: "grokbot", size: 24 }),
          createElement(GrokLogo, { size: 18 }),
        ),
      );
    });
    const img = host.querySelector<HTMLImageElement>("img.brand-img");
    expect(img).not.toBeNull();
    expect(img?.getAttribute("src")).toContain("grokbot");
    const grokSvg = host.querySelector<SVGElement>("svg.brand-ico");
    expect(grokSvg?.getAttribute("viewBox")).toBe("0 0 34 32");
  });

  it("renders the minimal Commands layout and opens the webhook modal on Connect", async () => {
    const { CommandsScreen } = await import("../screens/Commands");
    act(() => {
      root.render(createElement(CommandsScreen, {}));
    });
    await settle();

    // Minimal top-level layout: single Experimental heading suffix, no Local AI Apps grid, collapsed details, zero tooltips.
    expect(host.querySelector("h1")?.textContent).toBe("Commands Experimental");
    expect(host.querySelectorAll(".set-badge").length).toBe(0);
    expect(host.querySelector(".cmd-bots")).toBeNull();
    expect(host.textContent).not.toContain("Local AI Apps");
    expect(host.querySelectorAll("[title]")).toHaveLength(0);

    const starters = host.querySelectorAll(".cmd-starter");
    expect(starters).toHaveLength(3);
    expect(starters[0]?.querySelector("img.brand-img")?.getAttribute("src")).toContain("grokbot");

    const more = host.querySelector<HTMLDetailsElement>("details.cmd-more");
    expect(more).not.toBeNull();
    expect(more?.open).toBe(false);

    act(() => { (starters[0] as HTMLButtonElement).click(); });
    await settle();

    const dlg = document.body.querySelector<HTMLElement>(".cmd-dlg");
    expect(dlg).not.toBeNull();
    expect(dlg?.querySelector<HTMLDetailsElement>("details.cmd-adv")?.open).toBe(false);
    expect(dlg?.textContent).toContain("Connect an agent");
  });
});

describe("describeCommandConnection", () => {
  const grokWebhook: CommandWebhookDTO = {
    id: "webhook-grok",
    name: "GrokBot",
    preset: "grokbot",
    url: "https://api2.cursor.sh/automations/webhook/abc",
    host: "api2.cursor.sh",
    authMode: "bearer",
    authHeaderName: null,
    signaturePrefix: null,
    payloadFormat: "text",
    triggerPrefix: "grok",
    includeContext: false,
    extraHeaderNames: [],
    enabled: true,
    hasSecret: true,
    secretHint: "••1234",
  };

  const localTargets: CommandTarget[] = [
    { id: "claude-code", name: "Claude Code", installed: true, supportsDeepLink: false, kind: "local" },
    { id: "cursor", name: "Cursor", installed: false, supportsDeepLink: true, kind: "local" },
  ];

  it("summarizes a healthy default webhook and formats tooltips", () => {
    const conn = describeCommandConnection({
      defaultBotId: "webhook-grok",
      defaultFolder: "/Users/example/Code/resonant",
      bindings: [
        { id: "r1", folderPath: "~/Code/ops", botId: "openclaw" },
      ],
      targets: localTargets,
      webhooks: [
        grokWebhook,
        { ...grokWebhook, id: "webhook-openclaw", name: "OpenClaw", preset: "openclaw", host: "127.0.0.1:18789", enabled: true },
        { ...grokWebhook, id: "webhook-paused", name: "Paused Hook", enabled: false },
      ],
    });
    expect(conn).toMatchObject({
      targetId: "webhook-grok",
      name: "GrokBot",
      kind: "webhook",
      preset: "grokbot",
      detail: "api2.cursor.sh",
      status: "ok",
      statusNote: null,
      extraCount: 2,
      extraWebhookNames: ["OpenClaw"],
      folderRuleCount: 1,
      defaultFolderShort: "~/Code/resonant",
    });
    expect(commandSidebarTooltip(conn)).toBe("Connected to GrokBot (api2.cursor.sh)");
  });

  it("treats URL-token authMode=none without a secret as healthy", () => {
    const conn = describeCommandConnection({
      defaultBotId: "webhook-url",
      webhooks: [{ ...grokWebhook, id: "webhook-url", name: "Agent Thread", preset: "agent-thread", authMode: "none", hasSecret: false }],
    });
    expect(conn.status).toBe("ok");
    expect(conn.statusNote).toBeNull();
  });

  it("flags webhooks missing a required key or paused", () => {
    const missingKey = describeCommandConnection({
      defaultBotId: "webhook-grok",
      webhooks: [{ ...grokWebhook, hasSecret: false }],
    });
    expect(missingKey.status).toBe("warn");
    expect(missingKey.statusNote).toBe("Key missing");
    expect(missingKey.detail).toBe("api2.cursor.sh");

    const paused = describeCommandConnection({
      defaultBotId: "webhook-grok",
      webhooks: [{ ...grokWebhook, enabled: false }],
    });
    expect(paused.status).toBe("warn");
    expect(paused.statusNote).toBe("Paused");
    expect(commandSidebarTooltip(paused)).toBe("Connected to GrokBot (Paused)");
  });

  it("summarizes installed vs uninstalled local targets with defaultFolder", () => {
    const installed = describeCommandConnection({
      defaultBotId: "claude-code",
      defaultFolder: "/Users/example/Code/parakeet-swift",
      targets: localTargets,
      webhooks: [],
    });
    expect(installed).toMatchObject({
      targetId: "claude-code",
      name: "Claude Code",
      kind: "local",
      preset: null,
      detail: "~/Code/parakeet-swift",
      status: "ok",
      statusNote: null,
    });

    const missing = describeCommandConnection({
      defaultBotId: "cursor",
      targets: localTargets,
      webhooks: [],
    });
    expect(missing.status).toBe("warn");
    expect(missing.statusNote).toBe("Not installed");
  });

  it("never surfaces raw webhook UUIDs when a stale webhook id is missing", () => {
    const stale = describeCommandConnection({
      defaultBotId: "webhook-12345678-dead-beef",
      targets: localTargets,
      webhooks: [],
    });
    expect(stale.name).toBe("Webhook");
    expect(stale.status).toBe("warn");
    expect(stale.statusNote).toBe("Not configured");

    const loading = describeCommandConnection({
      defaultBotId: "webhook-12345678-dead-beef",
      targets: null,
      webhooks: null,
    });
    expect(loading.name).toBe("Webhook");
    expect(loading.status).toBe("neutral");
    expect(loading.statusNote).toBeNull();
  });
});

describe("Home sidebar Commands item and tab", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  let host: HTMLDivElement;
  let root: Root;

  const settle = async () => {
    for (let i = 0; i < 6; i++) await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
  };

  beforeEach(() => {
    vi.resetModules();
    vi.stubEnv("DEV", true);
    localStorage.clear();
    vi.stubGlobal("matchMedia", (query: string) => ({ matches: true, media: query, addEventListener() {}, removeEventListener() {} }));
    Element.prototype.scrollTo = vi.fn();
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => { root.unmount(); });
    host.remove();
    localStorage.clear();
    delete (Element.prototype as { scrollTo?: unknown }).scrollTo;
    vi.unstubAllEnvs();
    vi.unstubAllGlobals();
  });

  it("shows Commands in the Home sidebar, filters feed on click, and shows no connection pill on Home", async () => {
    const { App } = await import("../App");
    const { MeetingsProvider } = await import("../meetings");
    const { call } = await import("../bridge");
    const { announceSettingsChanged } = await import("../hotkeys");

    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await settle();

    const browseNav = () => host.querySelector<HTMLElement>('nav[aria-label="Browse"]');
    const sidebarCmdBtn = () => [...(browseNav()?.querySelectorAll("button") ?? [])].find((b) => b.getAttribute("data-ctx-id") === "command");

    expect(sidebarCmdBtn()).toBeDefined();
    expect(sidebarCmdBtn()?.textContent).toContain("Commands");
    expect(sidebarCmdBtn()?.getAttribute("data-tip")).toContain("Connected to Claude Code");

    expect(host.querySelector("h1")?.textContent).not.toContain("today");
    expect(host.querySelector(".home-cmd-pill")).toBeNull();

    // Save a GrokBot webhook as default and announce settings change.
    await act(async () => {
      await call("commands.webhooks.save", {
        name: "GrokBot",
        preset: "grokbot",
        url: "https://api2.cursor.sh/automations/webhook/demo",
        authMode: "bearer",
        payloadFormat: "text",
        secret: "sk-demo-1234",
        setAsDefault: true,
      });
      announceSettingsChanged();
    });
    await settle();

    expect(sidebarCmdBtn()?.getAttribute("data-tip")).toContain("Connected to GrokBot");

    // Clicking Commands in the left sidebar filters to command items and selects the Commands tab.
    act(() => { sidebarCmdBtn()!.click(); });
    await settle();

    expect(sidebarCmdBtn()?.getAttribute("aria-current")).toBe("page");
    const activeTab = [...host.querySelectorAll<HTMLElement>(".tab")].find((t) => t.getAttribute("aria-selected") === "true");
    expect(activeTab?.textContent).toBe("Commands");
    expect(host.querySelectorAll(".row")).toHaveLength(2);
  });

  it("hides Home sidebar Commands and tab when aiCommandsEnabled is false and restores when re-enabled", async () => {
    const { App } = await import("../App");
    const { MeetingsProvider } = await import("../meetings");
    const { call } = await import("../bridge");
    const { announceSettingsChanged } = await import("../hotkeys");

    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await settle();

    const sidebarCmdBtn = () =>
      [...(host.querySelector('nav[aria-label="Browse"]')?.querySelectorAll("button") ?? [])].find((b) => b.getAttribute("data-ctx-id") === "command");
    const commandsTab = () =>
      [...host.querySelectorAll<HTMLElement>(".tab")].find((t) => t.textContent === "Commands");

    // Select Commands filter first to verify disabling resets cleanly back to All.
    act(() => { sidebarCmdBtn()!.click(); });
    await settle();
    expect(sidebarCmdBtn()?.getAttribute("aria-current")).toBe("page");

    await act(async () => {
      await call("settings.update", { patch: { aiCommandsEnabled: false } });
      announceSettingsChanged();
    });
    await settle();

    expect(sidebarCmdBtn()).toBeUndefined();
    expect(commandsTab()).toBeUndefined();
    expect(host.querySelector(".home-cmd-pill")).toBeNull();
    const activeTabAfterDisable = [...host.querySelectorAll<HTMLElement>(".tab")].find((t) => t.getAttribute("aria-selected") === "true");
    expect(activeTabAfterDisable?.textContent).toBe("All");

    // Re-enabling restores sidebar Commands and Home tab.
    await act(async () => {
      await call("settings.update", { patch: { aiCommandsEnabled: true } });
      announceSettingsChanged();
    });
    await settle();

    expect(sidebarCmdBtn()).toBeDefined();
    expect(commandsTab()).toBeDefined();
  });
});

describe("guided command pairing, setup snippets, and reply UI", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  let host: HTMLDivElement;
  let root: Root;

  const settle = async () => {
    for (let i = 0; i < 6; i++) await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
  };

  beforeEach(() => {
    vi.resetModules();
    vi.stubEnv("DEV", true);
    vi.stubGlobal("matchMedia", (query: string) => ({ matches: true, media: query, addEventListener() {}, removeEventListener() {} }));
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(() => {
    act(() => root.unmount());
    host.remove();
    vi.unstubAllEnvs();
    vi.unstubAllGlobals();
  });

  it("builds compact (<920 chars) and full setup instructions with callback fallback and deep link", async () => {
    const { buildAgentSetupInstructions, COMMAND_REPLY_MODE_OPTIONS } = await import("../commands");
    expect(COMMAND_REPLY_MODE_OPTIONS.map((o) => o.value)).toEqual(["adaptive", "pill", "openApp"]);

    const callbackUrl = "http://127.0.0.1:49152/pairing/nonce123";
    const deepLinkUrl = "resonant://commands/connect?state=nonce123&preset=grokbot";

    const compact = buildAgentSetupInstructions({ preset: "grokbot", callbackUrl, deepLinkUrl, compact: true });
    expect(compact.length).toBeLessThanOrEqual(920);
    expect(compact).toContain(deepLinkUrl);
    expect(compact).toContain(callbackUrl);
    expect(compact).not.toContain("SSE/NDJSON");
    expect(compact).not.toContain('"secret"');

    const fullGrok = buildAgentSetupInstructions({ preset: "grokbot", callbackUrl, deepLinkUrl, compact: false });
    expect(fullGrok).toContain(deepLinkUrl);
    expect(fullGrok).toContain(`${callbackUrl}?url=`);
    expect(fullGrok).toContain("Webhook key");
    expect(fullGrok).not.toContain("SSE/NDJSON");
    expect(fullGrok).not.toContain('"secret"');

    const full = buildAgentSetupInstructions({ preset: "openclaw", callbackUrl, deepLinkUrl, compact: false });
    expect(full).toContain(callbackUrl);
    expect(full).toContain(`${callbackUrl}?url=`);
    expect(full).toContain(deepLinkUrl);
    expect(full).toContain("events");
  });

  it("parses JSON snippets, connect links, curl commands, bare HTTPS URLs, and rejects non-HTTPS setup links", async () => {
    const { parseManualSetupSnippet, inferWebhookPresetFromUrl } = await import("../commands");

    expect(inferWebhookPresetFromUrl("https://api2.cursor.sh/automations/webhook/abc")).toBe("grokbot");
    expect(inferWebhookPresetFromUrl("https://hooks.grok.com/routines/1")).toBe("grokbot");
    expect(inferWebhookPresetFromUrl("http://127.0.0.1:18789/hooks/agent")).toBe("openclaw");
    expect(inferWebhookPresetFromUrl("https://example.com/hook")).toBeNull();

    const parsedJson = parseManualSetupSnippet(
      "```json\n{\"name\":\"GrokHook\",\"url\":\"https://hooks.grok.com/v1/run\",\"authMode\":\"bearer\",\"secret\":\"tok_abc123\",\"payloadFormat\":\"text\"}\n```",
    );
    expect(parsedJson).toMatchObject({
      name: "GrokHook",
      url: "https://hooks.grok.com/v1/run",
      authMode: "bearer",
      secret: "tok_abc123",
    });

    const parsedDeepLink = parseManualSetupSnippet(
      "resonant://commands/connect?state=s1&url=https%3A%2F%2Fapi2.cursor.sh%2Fautomations%2Fwebhook%2F19ff9cc0&secret=ignored_secret",
    );
    expect(parsedDeepLink).toMatchObject({
      url: "https://api2.cursor.sh/automations/webhook/19ff9cc0",
      preset: "grokbot",
      name: "GrokBot",
      authMode: "bearer",
      payloadFormat: "text",
    });
    expect(parsedDeepLink?.secret).toBeUndefined();

    const parsedDevLink = parseManualSetupSnippet(
      "resonant-dev://commands/connect?url=https%3A%2F%2Fhooks.grok.com%2Fr1",
    );
    expect(parsedDevLink).toMatchObject({
      url: "https://hooks.grok.com/r1",
      preset: "grokbot",
    });

    const parsedWebBounce = parseManualSetupSnippet(
      "https://www.onresonant.com/connect?url=https%3A%2F%2Fapi2.cursor.sh%2Fautomations%2Fwebhook%2Fxyz&name=Fig",
    );
    expect(parsedWebBounce).toMatchObject({
      url: "https://api2.cursor.sh/automations/webhook/xyz",
      name: "Fig",
      preset: "grokbot",
      authMode: "bearer",
      payloadFormat: "text",
    });

    const parsedLoopbackLink = parseManualSetupSnippet(
      "http://127.0.0.1:49111/pairing/abc?url=https%3A%2F%2Fapi2.cursor.sh%2Fautomations%2Fwebhook%2Floop",
    );
    expect(parsedLoopbackLink).toMatchObject({
      url: "https://api2.cursor.sh/automations/webhook/loop",
      preset: "grokbot",
    });

    const parsedCurl = parseManualSetupSnippet(
      "curl -X POST https://api2.cursor.sh/automations/webhook/123 -H \"Authorization: Bearer gb_live_999\" -d '{\"text\":\"hello\"}'",
    );
    expect(parsedCurl).toMatchObject({
      url: "https://api2.cursor.sh/automations/webhook/123",
      preset: "grokbot",
      authMode: "bearer",
      payloadFormat: "text",
      secret: "gb_live_999",
    });

    const bareGrok = parseManualSetupSnippet("https://api2.cursor.sh/automations/webhook/42");
    expect(bareGrok).toMatchObject({
      url: "https://api2.cursor.sh/automations/webhook/42",
      preset: "grokbot",
      authMode: "bearer",
      payloadFormat: "text",
    });

    const proseSnippet = parseManualSetupSnippet(
      "Webhook URL: https://api2.cursor.sh/automations/webhook/19ff9cc0-6199-5113-bd03-8954999aaa25\nAdvanced: Bearer auth with {\"text\": \"...\"}.",
    );
    expect(proseSnippet).toMatchObject({
      url: "https://api2.cursor.sh/automations/webhook/19ff9cc0-6199-5113-bd03-8954999aaa25",
      preset: "grokbot",
      authMode: "bearer",
      payloadFormat: "text",
    });

    expect(parseManualSetupSnippet("http://insecure.example.com/hook")).toBeNull();
  });

  it("drives 1-click starter connect, Paste key & Connect, failure recovery, hasSecret confirm, and pairing errors", async () => {
    const mockBridge = await import("../mockBridge");
    const realMock = mockBridge.mock;
    let forceTestFailure = false;
    let pendingError: string | null = null;
    let testCallCount = 0;
    let lastTestedSecret: string | undefined;
    vi.spyOn(mockBridge, "mock").mockImplementation(async (method, params) => {
      if (method === "commands.pairing.pending" && pendingError) {
        const err = pendingError;
        pendingError = null;
        return { pending: null, error: err };
      }
      if (method === "commands.webhooks.test") {
        testCallCount += 1;
        lastTestedSecret = (params as { draft?: { secret?: string } } | undefined)?.draft?.secret;
      }
      if (method === "commands.webhooks.test" && forceTestFailure) {
        return {
          ok: false,
          statusCode: 401,
          latencyMs: 35,
          message: "Authentication rejected (HTTP 401). Check your webhook key.",
          responsePreview: null,
        };
      }
      if (
        method === "commands.webhooks.test"
        && (params as { draft?: { pairingSessionId?: string } } | undefined)?.draft?.pairingSessionId === "pair-sess-secret"
      ) {
        return {
          ok: true,
          statusCode: 200,
          latencyMs: 42,
          message: "HTTP 200 · 127.0.0.1:18789",
          responsePreview: null,
        };
      }
      return realMock(method, params);
    });

    const { CommandsScreen } = await import("../screens/Commands");
    const { call } = await import("../bridge");

    await call("clipboard.write", { text: "Connect this GrokBot webhook to Resonant..." });

    act(() => {
      root.render(createElement(CommandsScreen, {}));
    });
    await settle();

    // Reply mode dropdown updates settings.
    const select = Array.from(host.querySelectorAll<HTMLSelectElement>("select")).find((s) =>
      Array.from(s.options).some((o) => o.value === "openApp"),
    );
    expect(select).toBeDefined();
    await act(async () => {
      if (select) {
        select.value = "openApp";
        select.dispatchEvent(new Event("change", { bubbles: true }));
      }
    });
    await settle();
    const afterSettings = await call("settings.full");
    expect(afterSettings.aiCommandReplyMode).toBe("openApp");

    // Clicking GrokBot starter opens the modal AND immediately starts guided pairing.
    const starters = host.querySelectorAll<HTMLButtonElement>(".cmd-starter");
    expect(starters.length).toBeGreaterThanOrEqual(1);
    await act(async () => {
      starters[0]?.click();
    });
    await settle();

    const dlg = () => document.body.querySelector<HTMLElement>(".cmd-dlg");
    expect(dlg()).not.toBeNull();
    expect(dlg()?.textContent).toContain("Open GrokBot again");

    // Push a link without secret (the real GrokBot deep link case).
    await act(async () => {
      window.__resonantPush?.("commands.pairing", {
        sessionId: "pair-grok-link",
        preset: "grokbot",
        name: "GrokBot",
        url: "https://api2.cursor.sh/automations/webhook/19ff9cc0",
        authMode: "bearer",
        authHeaderName: null,
        signaturePrefix: null,
        payloadFormat: "text",
        hasSecret: false,
        secretHint: null,
        host: "api2.cursor.sh",
        source: "deeplink",
        verifiedSession: true,
      });
    });
    await settle();

    expect(dlg()?.textContent).toContain("Connect GrokBot");
    expect(dlg()?.textContent).toContain("api2.cursor.sh");
    const pasteConnectBtn = Array.from(dlg()?.querySelectorAll<HTMLButtonElement>("button") ?? []).find((b) =>
      b.textContent?.includes("Paste key & Connect"),
    );
    expect(pasteConnectBtn).toBeDefined();

    // Single-line prose on clipboard is rejected before calling commands.webhooks.test.
    await act(async () => {
      pasteConnectBtn?.click();
    });
    await settle();
    expect(dlg()?.textContent).toContain("Copy the Webhook key");
    expect(testCallCount).toBe(0);

    // Copied "Bearer <key>\n" strips prefix + trailing newline, then failed test keeps modal open with "Save anyway".
    await call("clipboard.write", { text: "Bearer gb_test_secret_12345\n" });
    forceTestFailure = true;
    await act(async () => {
      pasteConnectBtn?.click();
    });
    await settle();
    expect(testCallCount).toBe(1);
    expect(lastTestedSecret).toBe("gb_test_secret_12345");
    expect(dlg()?.textContent).toContain("HTTP 401");
    expect(dlg()?.textContent).toContain("Save anyway");

    // Now allow test to pass: Verify & Connect saves webhook and opens Connected screen!
    forceTestFailure = false;
    const verifyBtn = Array.from(dlg()?.querySelectorAll<HTMLButtonElement>("button") ?? []).find((b) =>
      b.textContent?.includes("Verify & Connect"),
    );
    expect(verifyBtn).toBeDefined();
    await act(async () => {
      verifyBtn?.click();
    });
    await settle();

    expect(dlg()?.textContent).toContain("GrokBot connected");
    expect(dlg()?.textContent).toContain("HTTP 200");
    expect(dlg()?.textContent).toContain("Send test again");
    const doneBtn = Array.from(dlg()?.querySelectorAll<HTMLButtonElement>("button") ?? []).find((b) => b.textContent?.trim() === "Done");
    await act(async () => {
      doneBtn?.click();
    });
    await settle();

    const listAfterSave = await call("commands.webhooks.list");
    expect(listAfterSave).toHaveLength(1);
    expect(listAfterSave[0]?.hasSecret).toBe(true);

    // Push a pairing payload that already captured a secret (loopback-post) and verify in-place connect.
    await act(async () => {
      window.__resonantPush?.("commands.pairing", {
        sessionId: "pair-sess-secret",
        preset: "openclaw",
        name: "OpenClaw Paired",
        url: "http://127.0.0.1:18789/hooks/agent",
        authMode: "bearer",
        authHeaderName: null,
        signaturePrefix: null,
        payloadFormat: "message",
        hasSecret: true,
        secretHint: "pair…7777",
        host: "127.0.0.1:18789",
        source: "loopback-post",
        verifiedSession: true,
      });
    });
    await settle();

    expect(dlg()?.textContent).toContain("Connect OpenClaw Paired");
    expect(dlg()?.textContent).toContain("Verify & Connect");
    const doneOrVerify = Array.from(dlg()?.querySelectorAll<HTMLButtonElement>("button") ?? []).find((b) =>
      b.textContent?.includes("Verify & Connect"),
    );
    await act(async () => {
      doneOrVerify?.click();
    });
    await settle();
    expect(dlg()?.textContent).toContain("OpenClaw Paired connected");

    const closeBtn = Array.from(dlg()?.querySelectorAll<HTMLButtonElement>("button") ?? []).find((b) => b.textContent?.trim() === "Done");
    await act(async () => {
      closeBtn?.click();
    });
    await settle();

    // Pairing error returned from commands.pairing.pending renders alert banner on nav.open.
    pendingError = "Webhook URL must use https:// (or http://localhost).";
    await act(async () => {
      window.__resonantPush?.("nav.open", { screen: "settings", section: "commands" });
    });
    await settle();
    expect(host.querySelector(".cmd-pair-err")?.textContent).toContain("Webhook URL must use https://");
  });

  it("renders command reply & collapsible steps on Feed/Commands cards and expands on nav.open", async () => {
    const { App } = await import("../App");
    const { MeetingsProvider } = await import("../meetings");
    const { call } = await import("../bridge");

    const hooks = await call("commands.webhooks.save", {
      name: "ReplyTest",
      preset: "grokbot",
      url: "https://hooks.example.com/reply-test",
      authMode: "bearer",
      secret: "reply_secret_123",
      payloadFormat: "text",
      includeContext: false,
      enabled: true,
    });
    const saved = hooks.find((w) => w.name === "ReplyTest");
    expect(saved).toBeDefined();

    const runOut = await call("commands.run", {
      prompt: "summarize repo status",
      botId: saved?.id,
    });
    expect(runOut.replyText).toBeTruthy();
    expect(runOut.steps?.length).toBeGreaterThan(0);

    act(() => {
      root.render(createElement(MeetingsProvider, null, createElement(App)));
    });
    await settle();

    if (runOut.itemId) {
      await act(async () => {
        window.__resonantPush?.("nav.open", { screen: "commands", itemId: runOut.itemId });
      });
      await settle();
    }

    expect(host.querySelector(".row-cmd-reply")).not.toBeNull();
    expect(host.querySelector(".row-cmd-steps")).not.toBeNull();
  });
});
