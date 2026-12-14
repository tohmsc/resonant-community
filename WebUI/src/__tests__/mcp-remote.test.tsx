// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { RemoteMCPConfigureParams, RemoteMCPStatus } from "../bridge";
import { MCPRemoteSection } from "../components/MCPRemoteSection";

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true });

let root: Root;
let host: HTMLDivElement;
let state: RemoteMCPStatus;
let calls: { method: string; params: unknown }[];

function makeStatus(overrides: Partial<RemoteMCPStatus> = {}): RemoteMCPStatus {
  return {
    enabled: false,
    running: false,
    port: null,
    localUrl: "http://127.0.0.1:19223/mcp",
    mode: "cloudflare_quick",
    tunnelState: "off",
    tunnelDetail: null,
    publicUrl: null,
    activeUrl: "http://127.0.0.1:19223/mcp",
    secretPathEnabled: false,
    secretPathUrl: null,
    bearerToken: "rmcp_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    pairingCode: "4K9P-7Q2M",
    customPublicUrl: "",
    hasCloudflareTunnelToken: false,
    cloudflaredInstalled: true,
    tailscaleInstalled: true,
    tailscaleRunning: true,
    tailscaleDnsName: "mac.tail1234.ts.net",
    hipaaBlocked: false,
    oauthClients: [],
    claudeCliCommand: "claude mcp add --transport http resonant http://127.0.0.1:19223/mcp",
    codexCliCommand: "codex mcp add resonant --url http://127.0.0.1:19223/mcp",
    httpJsonConfig: "{\"mcpServers\":{}}",
    ...overrides,
  };
}

function isConfigureParams(value: unknown): value is RemoteMCPConfigureParams {
  return (
    typeof value === "object" &&
    value !== null &&
    "enabled" in value &&
    typeof value.enabled === "boolean" &&
    "mode" in value &&
    typeof value.mode === "string"
  );
}

function readRevokePayload(value: unknown): { id?: string; all?: boolean } {
  if (typeof value !== "object" || value === null) return {};
  const id = "id" in value && typeof value.id === "string" ? value.id : undefined;
  const all = "all" in value && typeof value.all === "boolean" ? value.all : undefined;
  return { id, all };
}

function installNativeStub(customHandler?: (method: string, params: unknown) => unknown) {
  Object.assign(window, {
    webkit: {
      messageHandlers: {
        resonant: {
          postMessage: async (msg: { method: string; params: unknown }) => {
            calls.push({ method: msg.method, params: msg.params });
            if (customHandler) {
              return JSON.stringify(customHandler(msg.method, msg.params));
            }
            if (msg.method === "mcp.remoteStatus") {
              return JSON.stringify(state);
            }
            if (msg.method === "mcp.remoteConfigure" && isConfigureParams(msg.params)) {
              const p = msg.params;
              const publicUrl =
                p.enabled && p.mode === "cloudflare_quick"
                  ? "https://cloud-agent.trycloudflare.com/mcp"
                  : p.enabled && p.mode === "cloudflare_named"
                    ? "https://mcp.example.com/mcp"
                    : p.enabled && (p.mode === "tailscale_funnel" || p.mode === "tailscale_serve")
                      ? "https://mac.tail1234.ts.net:8443/mcp"
                      : null;
              const activeUrl = publicUrl ?? state.localUrl;
              const hasToken = p.clearCloudflareTunnelToken
                ? false
                : p.cloudflareTunnelToken
                  ? true
                  : state.hasCloudflareTunnelToken;
              const secretPathEnabled = p.secretPathEnabled ?? state.secretPathEnabled;
              const origin = activeUrl.replace(/\/mcp$/, "");
              state = makeStatus({
                ...state,
                enabled: p.enabled,
                running: p.enabled,
                port: p.enabled ? 19223 : null,
                mode: p.mode,
                tunnelState: p.enabled ? "ready" : "off",
                tunnelDetail: p.enabled ? "Tunnel active" : null,
                publicUrl,
                activeUrl,
                customPublicUrl: p.customPublicUrl ?? state.customPublicUrl,
                hasCloudflareTunnelToken: hasToken,
                secretPathEnabled,
                secretPathUrl: secretPathEnabled ? `${origin}/mcp/t/${state.bearerToken}` : null,
              });
              return JSON.stringify(state);
            }
            if (msg.method === "mcp.remoteRotateToken") {
              state = makeStatus({
                ...state,
                bearerToken: "rmcp_fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
              });
              return JSON.stringify(state);
            }
            if (msg.method === "mcp.remoteRotatePairingCode") {
              state = makeStatus({ ...state, pairingCode: "8M3X-9P4R" });
              return JSON.stringify(state);
            }
            if (msg.method === "mcp.remoteRevokeClient") {
              const rev = readRevokePayload(msg.params);
              state = makeStatus({
                ...state,
                oauthClients: rev.all
                  ? []
                  : state.oauthClients.filter((c) => c.id !== rev.id),
              });
              return JSON.stringify(state);
            }
            if (msg.method === "clipboard.write") {
              return JSON.stringify({ ok: true });
            }
            return JSON.stringify({ ok: true });
          },
        },
      },
    },
  });
}

async function flush() {
  for (let i = 0; i < 4; i++) {
    await act(async () => {
      await new Promise((r) => setTimeout(r, 0));
    });
  }
}

beforeEach(() => {
  calls = [];
  state = makeStatus();
  document.documentElement.classList.remove("platform-win");
  host = document.createElement("div");
  document.body.appendChild(host);
  root = createRoot(host);
});

afterEach(() => {
  act(() => root.unmount());
  host.remove();
  document.documentElement.classList.remove("platform-win");
});

describe("MCPRemoteSection", () => {
  it("renders disabled state, toggles enabled, and exposes remote URL + credentials", async () => {
    installNativeStub();
    await act(async () => {
      root.render(createElement(MCPRemoteSection, { active: true }));
    });
    await flush();

    expect(host.textContent).toContain("Remote MCP URL");
    expect(host.textContent).toContain("Off");

    const toggle = host.querySelector('button[aria-label="Enable Remote MCP URL"]');
    expect(toggle).not.toBeNull();
    await act(async () => {
      if (toggle instanceof HTMLElement) toggle.click();
    });
    await flush();

    expect(host.textContent).toContain("Live");
    expect(host.textContent).toContain("https://cloud-agent.trycloudflare.com/mcp");
    expect(host.textContent).toContain("4K9P-7Q2M");

    const copyUrlBtn = host.querySelector('button[aria-label="Copy MCP URL"]');
    await act(async () => {
      if (copyUrlBtn instanceof HTMLElement) copyUrlBtn.click();
    });
    await flush();
    expect(calls.some((c) => c.method === "clipboard.write")).toBe(true);

    const revealBtn = host.querySelector('button[aria-label="Reveal bearer token"]');
    await act(async () => {
      if (revealBtn instanceof HTMLElement) revealBtn.click();
    });
    expect(host.textContent).toContain(state.bearerToken);

    const rotateTokenBtn = Array.from(host.querySelectorAll("button")).find(
      (b) => b.textContent?.trim() === "Rotate token",
    );
    await act(async () => {
      if (rotateTokenBtn) rotateTokenBtn.click();
    });
    await flush();
    expect(host.textContent).toContain("rmcp_fedcba");
  });

  it("supports Custom Domain form, opt-in secret-path URL, and revoking OAuth clients", async () => {
    state = makeStatus({
      enabled: true,
      running: true,
      port: 19223,
      mode: "cloudflare_named",
      tunnelState: "ready",
      publicUrl: "https://mcp.example.com/mcp",
      activeUrl: "https://mcp.example.com/mcp",
      hasCloudflareTunnelToken: true,
      oauthClients: [
        { id: "c1", name: "Claude.ai", createdAt: "2026-12-10T07:00:00Z", lastUsedAt: null },
        { id: "c2", name: "OpenClaw", createdAt: "2026-12-10T07:05:00Z", lastUsedAt: null },
      ],
    });
    installNativeStub();

    await act(async () => {
      root.render(createElement(MCPRemoteSection, { active: true }));
    });
    await flush();

    expect(host.textContent).toContain("Authorized cloud apps (2)");
    expect(host.textContent).toContain("Claude.ai");

    const revokeOne = host.querySelector('button[aria-label="Revoke Claude.ai"]');
    await act(async () => {
      if (revokeOne instanceof HTMLElement) revokeOne.click();
    });
    await flush();
    expect(host.textContent).not.toContain("Claude.ai");
    expect(host.textContent).toContain("OpenClaw");

    const secretSwitch = host.querySelector('button[aria-label="Enable secret-path MCP URL"]');
    await act(async () => {
      if (secretSwitch instanceof HTMLElement) secretSwitch.click();
    });
    await flush();
    expect(host.textContent).toContain("Anyone with this URL can query your vault without OAuth");
    expect(host.querySelector('button[aria-label="Copy secret-path URL"]')).not.toBeNull();
  });

  it("blocks controls when HIPAA mode is active and updates on push events", async () => {
    state = makeStatus({
      hipaaBlocked: true,
      tunnelState: "blocked_hipaa",
    });
    installNativeStub();

    await act(async () => {
      root.render(createElement(MCPRemoteSection, { active: true }));
    });
    await flush();

    expect(host.textContent).toContain("HIPAA blocked");
    expect(host.textContent).toContain("disabled while HIPAA mode is on");

    const toggle = host.querySelector('button[aria-label="Enable Remote MCP URL"]');
    expect(toggle instanceof HTMLButtonElement ? toggle.disabled : false).toBe(true);

    // Push event clears HIPAA block and transitions to starting
    await act(async () => {
      window.__resonantPush?.(
        "mcp.remoteChanged",
        makeStatus({
          enabled: true,
          running: true,
          port: 19223,
          tunnelState: "starting",
          tunnelDetail: "Opening Cloudflare Quick Tunnel...",
        }),
      );
    });
    expect(host.textContent).toContain("Starting");
    expect(host.textContent).toContain("Opening Cloudflare Quick Tunnel...");
  });

  it("renders platform-specific cloudflared install hints and handles partial mocks safely", async () => {
    state = makeStatus({ cloudflaredInstalled: false });
    installNativeStub();

    await act(async () => {
      root.render(createElement(MCPRemoteSection, { active: true }));
    });
    await flush();
    expect(host.textContent).toContain("brew install cloudflared");

    act(() => root.unmount());
    root = createRoot(host);
    document.documentElement.classList.add("platform-win");
    await act(async () => {
      root.render(createElement(MCPRemoteSection, { active: true }));
    });
    await flush();
    expect(host.textContent).toContain("winget install Cloudflare.cloudflared");

    // Partial mock returning { ok: true } stays safely null without throwing.
    act(() => root.unmount());
    root = createRoot(host);
    installNativeStub(() => ({ ok: true }));
    await act(async () => {
      root.render(createElement(MCPRemoteSection, { active: true }));
    });
    await flush();
    expect(host.textContent).toBe("");
  });
});
