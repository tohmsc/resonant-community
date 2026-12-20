import type { RemoteMCPStatus } from "../bridge";
import { Icons } from "./Icons";
import { MCPRemoteCopyButton } from "./MCPRemoteCopyButton";

function maskKey(token: string): string {
  return `rmcp_${"•".repeat(12)}${token.slice(-6)}`;
}

/** Text that carries the API key, with the key masked until it is revealed. */
export function displaySecret(text: string, token: string, revealed: boolean): string {
  if (revealed || !token) return text;
  return text.split(token).join(maskKey(token));
}

interface ApiKeyProps {
  remote: RemoteMCPStatus;
  busy: boolean;
  revealed: boolean;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
  onToggleReveal: () => void;
  onRotateToken: () => void;
}

export function MCPRemoteApiKey({
  remote,
  busy,
  revealed,
  copiedKey,
  onCopy,
  onToggleReveal,
  onRotateToken,
}: ApiKeyProps) {
  const token = remote.bearerToken;
  const headers = [
    { id: "x-api-key", name: "X-API-Key", value: token },
    { id: "authorization", name: "Authorization", value: `Bearer ${token}` },
  ];

  return (
    <section className="mcp-remote-key" aria-label="MCP API key">
      <div className="mcp-remote-field-head">
        <div>
          <h3 className="mcp-remote-key-title">MCP API key</h3>
          <p className="mcp-remote-hint">Treat it like a password: it gives access to your vault.</p>
        </div>
        <button
          className="btn g sm"
          type="button"
          disabled={busy}
          onClick={onRotateToken}
          data-tip="Makes a new key. Apps using the old one stop working."
        >
          <Icons.refresh />
          Rotate token
        </button>
      </div>

      <div className="mcp-remote-codebox">
        <code>{displaySecret(token, token, revealed)}</code>
        <div className="mcp-remote-actions">
          <button
            className="btn g sm mcp-remote-reveal"
            type="button"
            onClick={onToggleReveal}
            aria-label={revealed ? "Hide bearer token" : "Reveal bearer token"}
            data-tip={revealed ? "Hide key" : "Reveal key"}
          >
            {revealed ? <Icons.eyeOff /> : <Icons.eye />}
            <span>{revealed ? "Hide" : "Reveal"}</span>
          </button>
          <MCPRemoteCopyButton
            copied={copiedKey === "bearer"}
            label="Copy API key"
            onCopy={() => onCopy("bearer", token)}
          />
        </div>
      </div>

      <div className="mcp-remote-headers">
        <span className="mcp-remote-label">Either header works</span>
        {headers.map((header) => (
          <div key={header.id} className="mcp-remote-header-row">
            <code>
              <b>{header.name}:</b> {displaySecret(header.value, token, revealed)}
            </code>
            <MCPRemoteCopyButton
              copied={copiedKey === header.id}
              label={`Copy ${header.name} header`}
              onCopy={() => onCopy(header.id, `${header.name}: ${header.value}`)}
            />
          </div>
        ))}
      </div>
    </section>
  );
}
