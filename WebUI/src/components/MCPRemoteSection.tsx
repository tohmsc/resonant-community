import { useCallback, useEffect, useRef, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import {
  call,
  onPush,
  type RemoteMCPConfigureParams,
  type RemoteMCPMode,
  type RemoteMCPStatus,
} from "../bridge";
import { byPlatform } from "../platform";
import { Icons } from "./Icons";
import {
  MCPRemoteClients,
  MCPRemoteConnectSnippets,
  MCPRemoteCopyButton,
  MCPRemoteCredentials,
} from "./MCPRemoteSnippets";

interface ModeOption {
  id: RemoteMCPMode;
  label: string;
  hint: string;
}

const MODE_OPTIONS: ModeOption[] = [
  { id: "cloudflare_quick", label: "Quick Tunnel", hint: "Instant HTTPS URL, no account" },
  { id: "cloudflare_named", label: "Custom Domain", hint: "Your own Cloudflare hostname" },
  { id: "tailscale_funnel", label: "Tailscale Funnel", hint: "Public *.ts.net HTTPS URL" },
  { id: "tailscale_serve", label: "Tailscale Serve", hint: "Private to your tailnet" },
  { id: "local", label: "Local HTTP", hint: "Loopback only or own reverse proxy" },
];

export function isRemoteMCPStatus(value: unknown): value is RemoteMCPStatus {
  if (typeof value !== "object" || value === null) return false;
  return (
    "activeUrl" in value &&
    typeof value.activeUrl === "string" &&
    "tunnelState" in value &&
    typeof value.tunnelState === "string" &&
    "oauthClients" in value &&
    Array.isArray(value.oauthClients)
  );
}

function toErrorMessage(err: unknown, fallback: string): string {
  return err instanceof Error ? err.message : fallback;
}

async function writeClipboardText(text: string): Promise<void> {
  try {
    await call("clipboard.write", { text });
  } catch (bridgeErr) {
    if (typeof navigator !== "undefined" && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(text);
      return;
    }
    throw bridgeErr;
  }
}

const TUNNEL_BADGES: Record<RemoteMCPStatus["tunnelState"], { tone: string; label: string }> = {
  ready: { tone: "ok", label: "Live" },
  starting: { tone: "warn", label: "Starting\u2026" },
  error: { tone: "bad", label: "Attention" },
  blocked_hipaa: { tone: "bad", label: "HIPAA blocked" },
  off: { tone: "", label: "Off" },
};

function statusBadgeInfo(remote: RemoteMCPStatus): { tone: string; label: string } {
  if (remote.hipaaBlocked) return TUNNEL_BADGES.blocked_hipaa;
  if (!remote.enabled) return TUNNEL_BADGES.off;
  return TUNNEL_BADGES[remote.tunnelState];
}

function cloudflareBinaryHint(remote: RemoteMCPStatus) {
  if (remote.cloudflaredInstalled) return null;
  const cmd = byPlatform("brew install cloudflared", "winget install Cloudflare.cloudflared");
  return (
    <div className="mcp-remote-notice">
      <strong>Install cloudflared</strong> to open a Cloudflare HTTPS tunnel:{" "}
      <code>{cmd}</code>
    </div>
  );
}

function tailscaleBinaryHint(remote: RemoteMCPStatus) {
  if (!remote.tailscaleInstalled) {
    const cmd = byPlatform(
      "Install Tailscale from tailscale.com or brew install --cask tailscale",
      "winget install Tailscale.Tailscale",
    );
    return (
      <div className="mcp-remote-notice">
        <strong>Install Tailscale</strong> to expose Resonant over <code>*.ts.net</code>:{" "}
        <code>{cmd}</code>
      </div>
    );
  }
  if (!remote.tailscaleRunning) {
    return (
      <div className="mcp-remote-notice">
        Tailscale is installed, but not connected. Sign in to your tailnet and retry.
      </div>
    );
  }
  return null;
}

function BinaryRequirementHint({
  mode,
  remote,
}: {
  mode: RemoteMCPMode;
  remote: RemoteMCPStatus;
}) {
  if (mode === "cloudflare_quick" || mode === "cloudflare_named") {
    return cloudflareBinaryHint(remote);
  }
  if (mode === "tailscale_funnel" || mode === "tailscale_serve") {
    return tailscaleBinaryHint(remote);
  }
  return null;
}

function CloudflareTokenField({
  hasSavedToken,
  value,
  busy,
  onChange,
}: {
  hasSavedToken: boolean;
  value: string;
  busy: boolean;
  onChange: (value: string) => void;
}) {
  const placeholder = hasSavedToken
    ? "Leave blank to keep saved token, or paste a replacement"
    : "Paste your Cloudflare Zero Trust tunnel token";

  return (
    <label className="mcp-remote-input-group">
      <span className="mcp-remote-label">
        Cloudflare Tunnel Token {hasSavedToken ? "(saved in secure storage)" : ""}
      </span>
      <input
        className="mcp-remote-input"
        type="password"
        value={value}
        disabled={busy}
        placeholder={placeholder}
        onChange={(e) => onChange(e.target.value)}
      />
    </label>
  );
}

interface CustomConfigFormProps {
  mode: RemoteMCPMode;
  remote: RemoteMCPStatus;
  customUrl: string;
  cfToken: string;
  busy: boolean;
  onCustomUrlChange: (value: string) => void;
  onCfTokenChange: (value: string) => void;
  onSave: () => void;
  onClearCfToken: () => void;
}

function CustomConfigForm({
  mode,
  remote,
  customUrl,
  cfToken,
  busy,
  onCustomUrlChange,
  onCfTokenChange,
  onSave,
  onClearCfToken,
}: CustomConfigFormProps) {
  if (mode !== "cloudflare_named" && mode !== "local") return null;

  const isNamed = mode === "cloudflare_named";
  const urlLabel = isNamed ? "Public HTTPS hostname or URL" : "Optional reverse-proxy HTTPS URL";

  return (
    <div className="mcp-remote-form">
      <label className="mcp-remote-input-group">
        <span className="mcp-remote-label">{urlLabel}</span>
        <input
          className="mcp-remote-input"
          type="url"
          value={customUrl}
          disabled={busy}
          placeholder="https://resonant-mcp.example.com/mcp"
          onChange={(e) => onCustomUrlChange(e.target.value)}
        />
      </label>

      {isNamed && (
        <CloudflareTokenField
          hasSavedToken={remote.hasCloudflareTunnelToken}
          value={cfToken}
          busy={busy}
          onChange={onCfTokenChange}
        />
      )}

      <div className="mcp-remote-form-actions">
        <button className="btn p sm" type="button" disabled={busy} onClick={onSave}>
          Save &amp; Apply
        </button>
        {isNamed && remote.hasCloudflareTunnelToken && (
          <button className="btn g sm" type="button" disabled={busy} onClick={onClearCfToken}>
            Clear saved token
          </button>
        )}
      </div>
    </div>
  );
}

interface ActiveBodyProps {
  remote: RemoteMCPStatus;
  mode: RemoteMCPMode;
  customUrl: string;
  cfToken: string;
  busy: boolean;
  errorMsg: string | null;
  copiedKey: string | null;
  badgeTone: string;
  onSelectMode: (mode: RemoteMCPMode) => void;
  onCustomUrlChange: (value: string) => void;
  onCfTokenChange: (value: string) => void;
  onSaveConfig: () => void;
  onClearCfToken: () => void;
  onCopy: (key: string, value: string) => void;
  onRotateToken: () => void;
  onRotatePairingCode: () => void;
  onToggleSecretPath: (checked: boolean) => void;
  onRevokeOne: (id: string) => void;
  onRevokeAll: () => void;
}

function MCPRemoteActiveBody({
  remote,
  mode,
  customUrl,
  cfToken,
  busy,
  errorMsg,
  copiedKey,
  badgeTone,
  onSelectMode,
  onCustomUrlChange,
  onCfTokenChange,
  onSaveConfig,
  onClearCfToken,
  onCopy,
  onRotateToken,
  onRotatePairingCode,
  onToggleSecretPath,
  onRevokeOne,
  onRevokeAll,
}: ActiveBodyProps) {
  const modeHint = MODE_OPTIONS.find((m) => m.id === mode)?.hint ?? "";
  const alertText = errorMsg ?? (remote.enabled ? remote.tunnelDetail : null);

  return (
    <>
      <div className="mcp-remote-modes" role="radiogroup" aria-label="Remote MCP tunnel mode">
        {MODE_OPTIONS.map((option) => {
          const selected = mode === option.id;
          return (
            <button
              key={option.id}
              type="button"
              role="radio"
              aria-checked={selected}
              disabled={busy}
              data-tip={option.hint}
              className={`mcp-remote-mode-btn${selected ? " active" : ""}`}
              onClick={() => onSelectMode(option.id)}
            >
              {option.label}
            </button>
          );
        })}
      </div>
      {modeHint && <p className="mcp-remote-hint">{modeHint}</p>}

      <BinaryRequirementHint mode={mode} remote={remote} />

      <CustomConfigForm
        mode={mode}
        remote={remote}
        customUrl={customUrl}
        cfToken={cfToken}
        busy={busy}
        onCustomUrlChange={onCustomUrlChange}
        onCfTokenChange={onCfTokenChange}
        onSave={onSaveConfig}
        onClearCfToken={onClearCfToken}
      />

      {alertText && (
        <p className="mcp-alert">
          <span className={`mcp-light ${errorMsg ? "bad" : badgeTone}`} aria-hidden="true" />
          <span>{alertText}</span>
        </p>
      )}

      {remote.enabled && (
        <>
          <div className="mcp-remote-field">
            <span className="mcp-remote-label">
              {remote.publicUrl ? "Remote HTTPS MCP URL" : "Local HTTP MCP URL"}
            </span>
            <div className="mcp-remote-urlbox">
              <code>{remote.activeUrl}</code>
              <MCPRemoteCopyButton
                copied={copiedKey === "active-url"}
                label="Copy MCP URL"
                onCopy={() => onCopy("active-url", remote.activeUrl)}
              />
            </div>
          </div>

          <MCPRemoteCredentials
            remote={remote}
            busy={busy}
            copiedKey={copiedKey}
            onCopy={onCopy}
            onRotateToken={onRotateToken}
            onRotatePairingCode={onRotatePairingCode}
            onToggleSecretPath={onToggleSecretPath}
          />

          <MCPRemoteClients
            clients={remote.oauthClients}
            busy={busy}
            onRevokeOne={onRevokeOne}
            onRevokeAll={onRevokeAll}
          />

          <MCPRemoteConnectSnippets
            remote={remote}
            copiedKey={copiedKey}
            onCopy={onCopy}
          />
        </>
      )}
    </>
  );
}

export function MCPRemoteSection({ active = true }: { active?: boolean }) {
  const [remote, setRemote] = useState<RemoteMCPStatus | null>(null);
  const [selectedMode, setSelectedMode] = useState<RemoteMCPMode>("cloudflare_quick");
  const [customUrl, setCustomUrl] = useState("");
  const [cfToken, setCfToken] = useState("");
  const [busy, setBusy] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const copyTimer = useRef<number | null>(null);

  const applySnapshot = useCallback((next: RemoteMCPStatus) => {
    setRemote(next);
    setSelectedMode(next.mode);
    setCustomUrl(next.customPublicUrl);
  }, []);

  useEffect(() => {
    if (!active) return;
    let cancelled = false;

    void call("mcp.remoteStatus").then(
      (res: unknown) => {
        if (cancelled || !isRemoteMCPStatus(res)) return;
        applySnapshot(res);
        setErrorMsg(null);
      },
      (err: unknown) => {
        if (!cancelled) {
          setErrorMsg(toErrorMessage(err, "Unable to load remote MCP settings."));
        }
      },
    );

    const off = onPush((event) => {
      if (event.name === "mcp.remoteChanged" && isRemoteMCPStatus(event.payload)) {
        applySnapshot(event.payload);
      }
    });

    return () => {
      cancelled = true;
      off();
    };
  }, [active, applySnapshot]);

  useEffect(() => {
    return () => {
      if (copyTimer.current !== null) clearTimeout(copyTimer.current);
    };
  }, []);

  const copyValue = useCallback(async (key: string, text: string) => {
    if (!text) return;
    try {
      await writeClipboardText(text);
    } catch (err) {
      setErrorMsg(toErrorMessage(err, "Copy failed."));
      return;
    }
    setCopiedKey(key);
    if (copyTimer.current !== null) clearTimeout(copyTimer.current);
    copyTimer.current = window.setTimeout(() => setCopiedKey(null), 1600);
  }, []);

  const runConfigure = useCallback(
    async (params: RemoteMCPConfigureParams) => {
      setBusy(true);
      setErrorMsg(null);
      try {
        const next: unknown = await call("mcp.remoteConfigure", params);
        if (isRemoteMCPStatus(next)) {
          applySnapshot(next);
          if (params.cloudflareTunnelToken) setCfToken("");
        }
      } catch (err) {
        setErrorMsg(toErrorMessage(err, "Could not update remote MCP configuration."));
      } finally {
        setBusy(false);
      }
    },
    [applySnapshot],
  );

  const runSimple = useCallback(
    async (task: () => Promise<unknown>) => {
      setBusy(true);
      setErrorMsg(null);
      try {
        const next = await task();
        if (isRemoteMCPStatus(next)) applySnapshot(next);
      } catch (err) {
        setErrorMsg(toErrorMessage(err, "Action failed."));
      } finally {
        setBusy(false);
      }
    },
    [applySnapshot],
  );

  if (!remote) {
    return errorMsg ? (
      <section className="mcp-remote">
        <p className="mcp-alert">
          <span className="mcp-light bad" aria-hidden="true" />
          <span>{errorMsg}</span>
        </p>
      </section>
    ) : null;
  }

  const badge = statusBadgeInfo(remote);
  const handleSelectMode = (nextMode: RemoteMCPMode) => {
    setSelectedMode(nextMode);
    if (nextMode === "cloudflare_named" && !remote.hasCloudflareTunnelToken && !customUrl.trim()) {
      return;
    }
    void runConfigure({
      enabled: remote.enabled,
      mode: nextMode,
      customPublicUrl: customUrl,
      secretPathEnabled: remote.secretPathEnabled,
    });
  };

  return (
    <section className="mcp-remote" aria-label="Remote MCP URL">
      <div className="mcp-bar">
        <div className="mcp-remote-title-wrap">
          <span className="mcp-bar-l">Remote MCP URL</span>
          <span className="mcp-remote-pill">
            <span className={`mcp-light ${badge.tone}`} aria-hidden="true" />
            <span>{badge.label}</span>
          </span>
        </div>
        <span className="mcp-bar-r">
          <Switch.Root
            className="sw"
            checked={remote.enabled}
            disabled={busy || remote.hipaaBlocked}
            onCheckedChange={(checked) =>
              void runConfigure({
                enabled: checked,
                mode: selectedMode,
                customPublicUrl: customUrl,
                secretPathEnabled: remote.secretPathEnabled,
              })
            }
            aria-label="Enable Remote MCP URL"
          >
            <Switch.Thumb className="sw-th" />
          </Switch.Root>
        </span>
      </div>

      <p className="mcp-remote-desc">
        Expose an OAuth-protected HTTPS MCP URL so cloud agents (Claude.ai, ChatGPT, remote Claude Code or Codex, and VPS workflows) can query your vault.
      </p>

      {remote.hipaaBlocked ? (
        <div className="mcp-remote-notice bad">
          <Icons.shield />
          <span>Remote MCP URLs and external tunnels are disabled while HIPAA mode is on.</span>
        </div>
      ) : (
        <MCPRemoteActiveBody
          remote={remote}
          mode={selectedMode}
          customUrl={customUrl}
          cfToken={cfToken}
          busy={busy}
          errorMsg={errorMsg}
          copiedKey={copiedKey}
          badgeTone={badge.tone}
          onSelectMode={handleSelectMode}
          onCustomUrlChange={setCustomUrl}
          onCfTokenChange={setCfToken}
          onSaveConfig={() =>
            void runConfigure({
              enabled: remote.enabled,
              mode: selectedMode,
              customPublicUrl: customUrl,
              cloudflareTunnelToken: cfToken || undefined,
              secretPathEnabled: remote.secretPathEnabled,
            })
          }
          onClearCfToken={() =>
            void runConfigure({
              enabled: remote.enabled,
              mode: selectedMode,
              customPublicUrl: customUrl,
              clearCloudflareTunnelToken: true,
              secretPathEnabled: remote.secretPathEnabled,
            })
          }
          onCopy={(key, val) => void copyValue(key, val)}
          onRotateToken={() => void runSimple(() => call("mcp.remoteRotateToken"))}
          onRotatePairingCode={() => void runSimple(() => call("mcp.remoteRotatePairingCode"))}
          onToggleSecretPath={(checked) =>
            void runConfigure({
              enabled: remote.enabled,
              mode: selectedMode,
              customPublicUrl: customUrl,
              secretPathEnabled: checked,
            })
          }
          onRevokeOne={(id) => void runSimple(() => call("mcp.remoteRevokeClient", { id }))}
          onRevokeAll={() => void runSimple(() => call("mcp.remoteRevokeClient", { all: true }))}
        />
      )}
    </section>
  );
}
