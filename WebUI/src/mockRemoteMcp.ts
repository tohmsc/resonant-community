import type { RemoteMCPOAuthClient, RemoteMCPMode, RemoteMCPStatus } from "./bridge";

interface MockRemoteConfigState {
  enabled: boolean;
  mode: RemoteMCPMode;
  customPublicUrl: string;
  secretPathEnabled: boolean;
  hasCloudflareTunnelToken: boolean;
  bearerToken: string;
  pairingCode: string;
  oauthClients: RemoteMCPOAuthClient[];
}

const VALID_REMOTE_MODES = new Set<RemoteMCPMode>([
  "local",
  "cloudflare_quick",
  "cloudflare_named",
  "tailscale_funnel",
  "tailscale_serve",
]);

let mockRemoteConfig: MockRemoteConfigState = {
  enabled: false,
  mode: "cloudflare_quick",
  customPublicUrl: "",
  secretPathEnabled: false,
  hasCloudflareTunnelToken: false,
  bearerToken: "rmcp_9a4c6e2f8b0d4e1a3c5f7b9d1e3a5c7f9b0d2e4a6c8e0f1a2b3c4d5e6f7a8b9c",
  pairingCode: "4K9P-7Q2M",
  oauthClients: [],
};

function normalizeMockPublicMcpUrl(raw: string): string {
  const trimmed = raw.trim().replace(/\/+$/, "");
  if (!trimmed) return "";
  return trimmed.endsWith("/mcp") ? trimmed : `${trimmed}/mcp`;
}

interface TunnelOutcome {
  publicUrl: string | null;
  tunnelState: RemoteMCPStatus["tunnelState"];
  tunnelDetail: string | null;
}

const STATIC_TUNNEL_OUTCOMES: Partial<Record<RemoteMCPMode, TunnelOutcome>> = {
  cloudflare_quick: {
    publicUrl: "https://resonant-demo-cloud.trycloudflare.com/mcp",
    tunnelState: "ready",
    tunnelDetail: "Cloudflare Quick Tunnel connected.",
  },
  tailscale_funnel: {
    publicUrl: "https://mac-studio.tail1234.ts.net:8443/mcp",
    tunnelState: "ready",
    tunnelDetail: "Tailscale Funnel active (public HTTPS).",
  },
  tailscale_serve: {
    publicUrl: "https://mac-studio.tail1234.ts.net:8443/mcp",
    tunnelState: "ready",
    tunnelDetail: "Tailscale Serve active (private to your tailnet).",
  },
};

function resolveNamedTunnelOutcome(cfg: MockRemoteConfigState): TunnelOutcome {
  const normalized = normalizeMockPublicMcpUrl(cfg.customPublicUrl);
  if (normalized && cfg.hasCloudflareTunnelToken) {
    return {
      publicUrl: normalized,
      tunnelState: "ready",
      tunnelDetail: "Cloudflare Named Tunnel connected.",
    };
  }
  return {
    publicUrl: null,
    tunnelState: "error",
    tunnelDetail: normalized
      ? "Cloudflare Tunnel Token is required for named tunnels."
      : "Public HTTPS URL is required.",
  };
}

function resolveTunnelOutcome(cfg: MockRemoteConfigState): TunnelOutcome {
  if (!cfg.enabled) {
    return { publicUrl: null, tunnelState: "off", tunnelDetail: null };
  }
  const fixed = STATIC_TUNNEL_OUTCOMES[cfg.mode];
  if (fixed) return fixed;
  if (cfg.mode === "cloudflare_named") {
    return resolveNamedTunnelOutcome(cfg);
  }
  const normalized = normalizeMockPublicMcpUrl(cfg.customPublicUrl);
  return {
    publicUrl: normalized || null,
    tunnelState: "ready",
    tunnelDetail: normalized
      ? "Listening locally with custom public URL."
      : "Listening locally on loopback only.",
  };
}

export function buildMockRemoteMcpStatus(): RemoteMCPStatus {
  const localUrl = "http://127.0.0.1:19223/mcp";
  const outcome = resolveTunnelOutcome(mockRemoteConfig);
  const activeUrl = outcome.publicUrl ?? localUrl;
  const origin = activeUrl.endsWith("/mcp") ? activeUrl.slice(0, -4) : activeUrl;
  const secretPathUrl = mockRemoteConfig.secretPathEnabled
    ? `${origin}/mcp/t/${mockRemoteConfig.bearerToken}`
    : null;

  return {
    enabled: mockRemoteConfig.enabled,
    running: mockRemoteConfig.enabled,
    port: mockRemoteConfig.enabled ? 19223 : null,
    localUrl,
    mode: mockRemoteConfig.mode,
    tunnelState: outcome.tunnelState,
    tunnelDetail: outcome.tunnelDetail,
    publicUrl: outcome.publicUrl,
    activeUrl,
    secretPathEnabled: mockRemoteConfig.secretPathEnabled,
    secretPathUrl,
    bearerToken: mockRemoteConfig.bearerToken,
    pairingCode: mockRemoteConfig.pairingCode,
    customPublicUrl: mockRemoteConfig.customPublicUrl,
    hasCloudflareTunnelToken: mockRemoteConfig.hasCloudflareTunnelToken,
    cloudflaredInstalled: true,
    tailscaleInstalled: true,
    tailscaleRunning: true,
    tailscaleDnsName: "mac-studio.tail1234.ts.net",
    hipaaBlocked: false,
    oauthClients: [...mockRemoteConfig.oauthClients],
    claudeCliCommand: `claude mcp add --transport http resonant ${activeUrl}`,
    codexCliCommand: `codex mcp add resonant --url ${activeUrl}`,
    httpJsonConfig: JSON.stringify(
      {
        mcpServers: {
          resonant: {
            type: "http",
            url: activeUrl,
            headers: { Authorization: `Bearer ${mockRemoteConfig.bearerToken}` },
          },
        },
      },
      null,
      2,
    ),
  };
}

function readBoolProp(raw: object, key: string): boolean | undefined {
  const entry = Object.entries(raw).find(([k]) => k === key);
  return entry && typeof entry[1] === "boolean" ? entry[1] : undefined;
}

function readStringProp(raw: object, key: string): string | undefined {
  const entry = Object.entries(raw).find(([k]) => k === key);
  return entry && typeof entry[1] === "string" ? entry[1] : undefined;
}

function randomMockHex(length: number): string {
  const chars = "0123456789abcdef";
  let out = "";
  for (let i = 0; i < length; i++) {
    out += chars[Math.floor(Math.random() * chars.length)] ?? "0";
  }
  return out;
}

function randomMockPairingCode(): string {
  const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
  const pick = () => {
    let part = "";
    for (let i = 0; i < 4; i++) {
      part += alphabet[Math.floor(Math.random() * alphabet.length)] ?? "0";
    }
    return part;
  };
  return `${pick()}-${pick()}`;
}

function parseRemoteMode(raw: string): RemoteMCPMode | null {
  for (const candidate of VALID_REMOTE_MODES) {
    if (candidate === raw) return candidate;
  }
  return null;
}

function nextCloudflareTokenState(obj: object, current: boolean): boolean {
  if (readBoolProp(obj, "clearCloudflareTunnelToken")) return false;
  const cfToken = (readStringProp(obj, "cloudflareTunnelToken") ?? "").trim();
  return cfToken ? true : current;
}

function applyRemoteConfigure(obj: object): void {
  const enabled = readBoolProp(obj, "enabled");
  const parsedMode = parseRemoteMode(readStringProp(obj, "mode") ?? "");
  if (enabled === undefined || parsedMode === null) {
    throw new Error("Invalid remote MCP configuration parameters.");
  }
  const customUrl = (readStringProp(obj, "customPublicUrl") ?? "").trim();
  const secretPath = readBoolProp(obj, "secretPathEnabled") ?? false;
  mockRemoteConfig = {
    ...mockRemoteConfig,
    enabled,
    mode: parsedMode,
    customPublicUrl: customUrl,
    secretPathEnabled: secretPath,
    hasCloudflareTunnelToken: nextCloudflareTokenState(obj, mockRemoteConfig.hasCloudflareTunnelToken),
  };
}

function applyRemoteRevoke(obj: object): void {
  const revokeAll = readBoolProp(obj, "all") ?? false;
  const id = readStringProp(obj, "id")?.trim() ?? "";
  mockRemoteConfig = {
    ...mockRemoteConfig,
    oauthClients: revokeAll
      ? []
      : mockRemoteConfig.oauthClients.filter((c) => c.id !== id),
  };
}

export function mockRemoteMcpCall(method: string, params: unknown): RemoteMCPStatus {
  const obj = typeof params === "object" && params !== null ? params : {};
  if (method === "mcp.remoteStatus") {
    return buildMockRemoteMcpStatus();
  }
  if (method === "mcp.remoteConfigure") {
    applyRemoteConfigure(obj);
  } else if (method === "mcp.remoteRotateToken") {
    mockRemoteConfig = {
      ...mockRemoteConfig,
      bearerToken: `rmcp_${randomMockHex(64)}`,
    };
  } else if (method === "mcp.remoteRotatePairingCode") {
    mockRemoteConfig = {
      ...mockRemoteConfig,
      pairingCode: randomMockPairingCode(),
    };
  } else if (method === "mcp.remoteRevokeClient") {
    applyRemoteRevoke(obj);
  }
  const status = buildMockRemoteMcpStatus();
  queueMicrotask(() => window.__resonantPush?.("mcp.remoteChanged", status));
  return status;
}
