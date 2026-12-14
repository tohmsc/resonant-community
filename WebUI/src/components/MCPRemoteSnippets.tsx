import { useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { Tabs } from "@base-ui/react/tabs";
import type { RemoteMCPStatus } from "../bridge";
import { Icons } from "./Icons";

interface CopyButtonProps {
  copied: boolean;
  label: string;
  onCopy: () => void;
}

export function MCPRemoteCopyButton({ copied, label, onCopy }: CopyButtonProps) {
  return (
    <button
      className="btn g sm mcp-copy"
      type="button"
      onClick={onCopy}
      aria-label={label}
      data-tip={copied ? "Copied" : label}
    >
      {copied ? <Icons.check /> : <Icons.copy />}
      <span>{copied ? "Copied" : "Copy"}</span>
    </button>
  );
}

function SecretPathField({
  remote,
  busy,
  showSecret,
  copiedKey,
  onCopy,
  onToggleSecretPath,
}: {
  remote: RemoteMCPStatus;
  busy: boolean;
  showSecret: boolean;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
  onToggleSecretPath: (enabled: boolean) => void;
}) {
  const maskedUrl = `${remote.activeUrl.replace(/\/mcp$/, "")}/mcp/t/\u2022\u2022\u2022\u2022\u2022\u2022`;
  const secretUrl = remote.secretPathUrl;

  return (
    <div className="mcp-remote-secret-block">
      <div className="mcp-remote-field-head">
        <div>
          <span className="mcp-remote-label">Secret-path URL (for apps without custom headers)</span>
          <p className="mcp-remote-hint">
            Anyone with this URL can query your vault without OAuth or an Authorization header.
          </p>
        </div>
        <Switch.Root
          className="sw"
          checked={remote.secretPathEnabled}
          disabled={busy}
          onCheckedChange={onToggleSecretPath}
          aria-label="Enable secret-path MCP URL"
        >
          <Switch.Thumb className="sw-th" />
        </Switch.Root>
      </div>
      {remote.secretPathEnabled && secretUrl && (
        <div className="mcp-remote-urlbox">
          <code>{showSecret ? secretUrl : maskedUrl}</code>
          <MCPRemoteCopyButton
            copied={copiedKey === "secret-url"}
            label="Copy secret-path URL"
            onCopy={() => onCopy("secret-url", secretUrl)}
          />
        </div>
      )}
    </div>
  );
}

interface CredentialsProps {
  remote: RemoteMCPStatus;
  busy: boolean;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
  onRotateToken: () => void;
  onRotatePairingCode: () => void;
  onToggleSecretPath: (enabled: boolean) => void;
}

export function MCPRemoteCredentials({
  remote,
  busy,
  copiedKey,
  onCopy,
  onRotateToken,
  onRotatePairingCode,
  onToggleSecretPath,
}: CredentialsProps) {
  const [showBearer, setShowBearer] = useState(false);
  const maskedToken = `rmcp_${"\u2022".repeat(12)}${remote.bearerToken.slice(-6)}`;

  return (
    <div className="mcp-remote-creds">
      <div className="mcp-remote-field">
        <div className="mcp-remote-field-head">
          <span className="mcp-remote-label">Pairing code (for OAuth browser sign-in)</span>
          <div className="mcp-remote-actions">
            <MCPRemoteCopyButton
              copied={copiedKey === "pairing"}
              label="Copy pairing code"
              onCopy={() => onCopy("pairing", remote.pairingCode)}
            />
            <button
              className="btn g sm"
              type="button"
              disabled={busy}
              onClick={onRotatePairingCode}
              data-tip="Generate a new pairing code"
            >
              Rotate pairing code
            </button>
          </div>
        </div>
        <div className="mcp-remote-codebox">
          <code>{remote.pairingCode}</code>
        </div>
      </div>

      <div className="mcp-remote-field">
        <div className="mcp-remote-field-head">
          <span className="mcp-remote-label">Bearer token (for scripts and CLI headers)</span>
          <div className="mcp-remote-actions">
            <button
              className="btn g sm"
              type="button"
              onClick={() => setShowBearer((prev) => !prev)}
              aria-label={showBearer ? "Hide bearer token" : "Reveal bearer token"}
              data-tip={showBearer ? "Hide token" : "Reveal token"}
            >
              {showBearer ? <Icons.eyeOff /> : <Icons.eye />}
              <span>{showBearer ? "Hide" : "Reveal"}</span>
            </button>
            <MCPRemoteCopyButton
              copied={copiedKey === "bearer"}
              label="Copy bearer token"
              onCopy={() => onCopy("bearer", remote.bearerToken)}
            />
            <button
              className="btn g sm"
              type="button"
              disabled={busy}
              onClick={onRotateToken}
              data-tip="Invalidate old bearer token and issue a new one"
            >
              Rotate token
            </button>
          </div>
        </div>
        <div className="mcp-remote-codebox">
          <code>{showBearer ? remote.bearerToken : maskedToken}</code>
        </div>
      </div>

      <SecretPathField
        remote={remote}
        busy={busy}
        showSecret={showBearer}
        copiedKey={copiedKey}
        onCopy={onCopy}
        onToggleSecretPath={onToggleSecretPath}
      />
    </div>
  );
}

interface ClientsProps {
  clients: RemoteMCPStatus["oauthClients"];
  busy: boolean;
  onRevokeOne: (id: string) => void;
  onRevokeAll: () => void;
}

export function MCPRemoteClients({
  clients,
  busy,
  onRevokeOne,
  onRevokeAll,
}: ClientsProps) {
  if (clients.length === 0) {
    return (
      <p className="mcp-remote-hint">
        No cloud OAuth clients authorized yet. When an app connects via OAuth, approve it using the pairing code above.
      </p>
    );
  }

  return (
    <div className="mcp-remote-clients">
      <div className="mcp-remote-field-head">
        <span className="mcp-remote-label">Authorized cloud apps ({clients.length})</span>
        <button
          className="btn g sm"
          type="button"
          disabled={busy}
          onClick={onRevokeAll}
        >
          Revoke all
        </button>
      </div>
      <ul className="mcp-remote-client-list">
        {clients.map((client) => (
          <li key={client.id} className="mcp-remote-client-row">
            <div className="mcp-remote-client-meta">
              <span className="mcp-remote-client-name">{client.name}</span>
              <span className="mcp-remote-client-date">
                {client.lastUsedAt ? `Used ${client.lastUsedAt}` : `Added ${client.createdAt}`}
              </span>
            </div>
            <button
              className="btn g sm"
              type="button"
              disabled={busy}
              onClick={() => onRevokeOne(client.id)}
              aria-label={`Revoke ${client.name}`}
            >
              Revoke
            </button>
          </li>
        ))}
      </ul>
    </div>
  );
}

interface SnippetsProps {
  remote: RemoteMCPStatus;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
}

export function MCPRemoteConnectSnippets({
  remote,
  copiedKey,
  onCopy,
}: SnippetsProps) {
  return (
    <details className="mcp-manual mcp-remote-snippets">
      <summary className="mcp-link">Connect cloud &amp; CLI clients</summary>
      <div className="mcp-manual-body">
        <Tabs.Root defaultValue="oauth" className="mcp-tabs">
          <Tabs.List className="seg" aria-label="Remote MCP client setup">
            <Tabs.Tab value="oauth" className="seg-btn">Claude.ai / ChatGPT</Tabs.Tab>
            <Tabs.Tab value="claude" className="seg-btn">Claude Code</Tabs.Tab>
            <Tabs.Tab value="codex" className="seg-btn">Codex</Tabs.Tab>
            <Tabs.Tab value="json" className="seg-btn">HTTP JSON</Tabs.Tab>
          </Tabs.List>

          <Tabs.Panel value="oauth" className="mcp-tab-panel">
            <p className="mcp-remote-hint">
              Paste your Remote MCP URL into the connector field. When redirected to Resonant, enter pairing code <code>{remote.pairingCode}</code>.
            </p>
            <div className="mcp-code-head">
              <span className="mcp-code-hint">MCP Server URL</span>
              <MCPRemoteCopyButton
                copied={copiedKey === "oauth-url"}
                label="Copy remote MCP URL"
                onCopy={() => onCopy("oauth-url", remote.activeUrl)}
              />
            </div>
            <pre className="mcp-pre"><code>{remote.activeUrl}</code></pre>
          </Tabs.Panel>

          <Tabs.Panel value="claude" className="mcp-tab-panel">
            <div className="mcp-code-head">
              <span className="mcp-code-hint">Run anywhere (local or remote machine)</span>
              <MCPRemoteCopyButton
                copied={copiedKey === "claude-cli"}
                label="Copy Claude Code command"
                onCopy={() => onCopy("claude-cli", remote.claudeCliCommand)}
              />
            </div>
            <pre className="mcp-pre"><code>{remote.claudeCliCommand}</code></pre>
          </Tabs.Panel>

          <Tabs.Panel value="codex" className="mcp-tab-panel">
            <div className="mcp-code-head">
              <span className="mcp-code-hint">Add URL to Codex CLI</span>
              <MCPRemoteCopyButton
                copied={copiedKey === "codex-cli"}
                label="Copy Codex command"
                onCopy={() => onCopy("codex-cli", remote.codexCliCommand)}
              />
            </div>
            <pre className="mcp-pre"><code>{remote.codexCliCommand}</code></pre>
          </Tabs.Panel>

          <Tabs.Panel value="json" className="mcp-tab-panel">
            <div className="mcp-code-head">
              <span className="mcp-code-hint">Bearer auth config (Cursor, OpenClaw, n8n, custom agents)</span>
              <MCPRemoteCopyButton
                copied={copiedKey === "http-json"}
                label="Copy HTTP JSON config"
                onCopy={() => onCopy("http-json", remote.httpJsonConfig)}
              />
            </div>
            <pre className="mcp-pre"><code>{remote.httpJsonConfig}</code></pre>
          </Tabs.Panel>
        </Tabs.Root>
      </div>
    </details>
  );
}
