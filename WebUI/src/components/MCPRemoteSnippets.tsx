import { useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { Tabs } from "@base-ui/react/tabs";
import type { RemoteMCPStatus } from "../bridge";
import { Icons } from "./Icons";
import { displaySecret, MCPRemoteApiKey } from "./MCPRemoteApiKey";
import { MCPRemoteCopyButton } from "./MCPRemoteCopyButton";

function SecretPathField({
  remote,
  endpointReady = true,
  busy,
  showSecret,
  copiedKey,
  onCopy,
  onToggleSecretPath,
}: {
  remote: RemoteMCPStatus;
  endpointReady?: boolean;
  busy: boolean;
  showSecret: boolean;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
  onToggleSecretPath: (enabled: boolean) => void;
}) {
  const secretUrl = remote.secretPathUrl;

  return (
    <div className="mcp-remote-secret-block">
      <div className="mcp-remote-field-head">
        <div>
          <span className="mcp-remote-label">Secret-path URL, for apps that can’t send headers</span>
          <p className="mcp-remote-hint">
            Anyone with this URL can query your vault without OAuth or a header: your API key is part of it.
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
      {endpointReady && remote.secretPathEnabled && secretUrl && (
        <div className="mcp-remote-urlbox">
          <code>{displaySecret(secretUrl, remote.bearerToken, showSecret)}</code>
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

interface AccessProps extends Omit<ClientsProps, "clients"> {
  remote: RemoteMCPStatus;
  endpointReady?: boolean;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
  onRotateToken: () => void;
  onRotatePairingCode: () => void;
  onToggleSecretPath: (enabled: boolean) => void;
}

/** Everything that lets a client in. One reveal switch covers every place the key appears. */
export function MCPRemoteAccess({
  remote,
  endpointReady = true,
  busy,
  copiedKey,
  onCopy,
  onRotateToken,
  onRotatePairingCode,
  onToggleSecretPath,
  onRevokeOne,
  onRevokeAll,
}: AccessProps) {
  const [showKey, setShowKey] = useState(false);

  return (
    <>
      <MCPRemoteApiKey
        remote={remote}
        busy={busy}
        revealed={showKey}
        copiedKey={copiedKey}
        onCopy={onCopy}
        onToggleReveal={() => setShowKey((prev) => !prev)}
        onRotateToken={onRotateToken}
      />

      {endpointReady && (
        <MCPRemoteConnectSnippets remote={remote} showKey={showKey} copiedKey={copiedKey} onCopy={onCopy} />
      )}

      <div className="mcp-remote-field mcp-remote-secret-block">
        <span className="mcp-remote-label">Pairing code, for apps that sign in through your browser (OAuth)</span>
        <div className="mcp-remote-codebox">
          <code className="mcp-remote-pairing">{remote.pairingCode}</code>
          <div className="mcp-remote-actions">
            <button
              className="btn g sm"
              type="button"
              disabled={busy}
              onClick={onRotatePairingCode}
              aria-label="Rotate pairing code"
              data-tip="Generate a new pairing code"
            >
              <Icons.refresh />
              Rotate
            </button>
            <MCPRemoteCopyButton
              copied={copiedKey === "pairing"}
              label="Copy pairing code"
              onCopy={() => onCopy("pairing", remote.pairingCode)}
            />
          </div>
        </div>
        <MCPRemoteClients
          clients={remote.oauthClients}
          busy={busy}
          onRevokeOne={onRevokeOne}
          onRevokeAll={onRevokeAll}
        />
      </div>

      <SecretPathField
        remote={remote}
        endpointReady={endpointReady}
        busy={busy}
        showSecret={showKey}
        copiedKey={copiedKey}
        onCopy={onCopy}
        onToggleSecretPath={onToggleSecretPath}
      />
    </>
  );
}

interface ClientsProps {
  clients: RemoteMCPStatus["oauthClients"];
  busy: boolean;
  onRevokeOne: (id: string) => void;
  onRevokeAll: () => void;
}

function MCPRemoteClients({
  clients,
  busy,
  onRevokeOne,
  onRevokeAll,
}: ClientsProps) {
  if (clients.length === 0) {
    return (
      <p className="mcp-remote-hint">
        No apps signed in yet. When one asks, enter this code to approve it.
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

interface SnippetProps {
  id: string;
  hint: string;
  copyLabel: string;
  value: string;
  shown?: string;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
}

function Snippet({ id, hint, copyLabel, value, shown = value, copiedKey, onCopy }: SnippetProps) {
  return (
    <div>
      <div className="mcp-code-head">
        <span className="mcp-code-hint">{hint}</span>
        <MCPRemoteCopyButton copied={copiedKey === id} label={copyLabel} onCopy={() => onCopy(id, value)} />
      </div>
      <pre className="mcp-pre"><code>{shown}</code></pre>
    </div>
  );
}

interface SnippetsProps {
  remote: RemoteMCPStatus;
  showKey: boolean;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
}

function MCPRemoteConnectSnippets({ remote, showKey, copiedKey, onCopy }: SnippetsProps) {
  const shown = (text: string) => displaySecret(text, remote.bearerToken, showKey);
  const codexKeyCommand = `${remote.codexCliCommand} --bearer-token-env-var RESONANT_MCP_API_KEY`;

  return (
    <div className="mcp-remote-field mcp-remote-snippets">
      <span className="mcp-remote-label">Connect an app</span>
      <Tabs.Root defaultValue="claude" className="mcp-tabs">
        <Tabs.List className="seg" aria-label="Remote MCP client setup">
          <Tabs.Tab value="claude" className="seg-btn">Claude Code</Tabs.Tab>
          <Tabs.Tab value="codex" className="seg-btn">Codex</Tabs.Tab>
          <Tabs.Tab value="json" className="seg-btn">HTTP JSON</Tabs.Tab>
          <Tabs.Tab value="oauth" className="seg-btn">Claude / ChatGPT</Tabs.Tab>
        </Tabs.List>

        <Tabs.Panel value="claude" className="mcp-tab-panel">
          <Snippet
            id="claude-cli"
            hint="Run this on the computer you want to connect"
            copyLabel="Copy Claude Code command"
            value={remote.claudeCliCommand}
            shown={shown(remote.claudeCliCommand)}
            copiedKey={copiedKey}
            onCopy={onCopy}
          />
          <p className="mcp-remote-hint">Your API key is included when you copy. <code>X-API-Key</code> works in place of <code>Authorization: Bearer</code>.</p>
        </Tabs.Panel>

        <Tabs.Panel value="codex" className="mcp-tab-panel">
          <Snippet
            id="codex-cli"
            hint="Sign in through your browser with the pairing code"
            copyLabel="Copy Codex command"
            value={remote.codexCliCommand}
            copiedKey={copiedKey}
            onCopy={onCopy}
          />
          <Snippet
            id="codex-key"
            hint="Or use your API key, saved as RESONANT_MCP_API_KEY on that computer"
            copyLabel="Copy Codex API key command"
            value={codexKeyCommand}
            copiedKey={copiedKey}
            onCopy={onCopy}
          />
        </Tabs.Panel>

        <Tabs.Panel value="json" className="mcp-tab-panel">
          <Snippet
            id="http-json"
            hint="For Cursor, OpenClaw, n8n and custom agents"
            copyLabel="Copy HTTP JSON config"
            value={remote.httpJsonConfig}
            shown={shown(remote.httpJsonConfig)}
            copiedKey={copiedKey}
            onCopy={onCopy}
          />
          <p className="mcp-remote-hint">Your API key is included when you copy. An app that asks for an API key header can send <code>X-API-Key</code> instead.</p>
        </Tabs.Panel>

        <Tabs.Panel value="oauth" className="mcp-tab-panel">
          <Snippet
            id="oauth-url"
            hint="Paste this URL into the connector field"
            copyLabel="Copy remote MCP URL"
            value={remote.activeUrl}
            copiedKey={copiedKey}
            onCopy={onCopy}
          />
          <p className="mcp-remote-hint">When Resonant opens, enter pairing code <code>{remote.pairingCode}</code>. Apps in the cloud need one of the public internet options.</p>
        </Tabs.Panel>
      </Tabs.Root>
    </div>
  );
}
