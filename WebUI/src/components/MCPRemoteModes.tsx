import type { RemoteMCPMode, RemoteMCPStatus } from "../bridge";
import { byPlatform, thisDevice } from "../platform";
import { Icons } from "./Icons";
import { MCPRemoteCopyButton } from "./MCPRemoteCopyButton";

interface ModeOption {
  id: RemoteMCPMode;
  label: string;
  hint: string;
}

interface ModeGroup {
  id: string;
  label: string;
  options: ModeOption[];
}

// Read at render time: the Mac/PC wording depends on the host window.
function modeGroups(): ModeGroup[] {
  return [
    {
      id: "private",
      label: "Your own computers",
      options: [
        { id: "tailscale_serve", label: "Tailscale Serve", hint: "Private to your tailnet, over HTTPS" },
        { id: "lan", label: "Local network", hint: "Same Wi-Fi or LAN, or your Tailscale IP" },
        { id: "local", label: `${byPlatform("This Mac", "This PC")} only`, hint: "Loopback only (reverse proxy decides external access)" },
      ],
    },
    {
      id: "public",
      label: "Public internet",
      options: [
        { id: "cloudflare_quick", label: "Quick Tunnel", hint: "Instant HTTPS URL, no account" },
        { id: "tailscale_funnel", label: "Tailscale Funnel", hint: "Public *.ts.net HTTPS URL" },
        { id: "cloudflare_named", label: "Custom Domain", hint: "Your own Cloudflare hostname" },
      ],
    },
  ];
}

function urlHost(url: string): string {
  return url.replace(/^https?:\/\//, "").replace(/[:/].*$/, "");
}

/** The address Resonant already found for a private mode, shown before it is turned on. */
function detectedAddress(mode: RemoteMCPMode, remote: RemoteMCPStatus): string | null {
  if (mode === "lan" && remote.lanUrl) return urlHost(remote.lanUrl);
  if (mode !== "tailscale_serve" || !remote.tailscaleRunning) return null;
  if (remote.tailscaleDnsName) return remote.tailscaleDnsName;
  return remote.tailscaleIp ?? null;
}

interface ModePickerProps {
  remote: RemoteMCPStatus;
  mode: RemoteMCPMode;
  busy: boolean;
  onSelectMode: (mode: RemoteMCPMode) => void;
}

export function MCPRemoteModePicker({ remote, mode, busy, onSelectMode }: ModePickerProps) {
  return (
    <div className="mcp-remote-modes" role="radiogroup" aria-label="Who can connect">
      {modeGroups().map((group) => (
        <div key={group.id} className="mcp-remote-mode-group" role="presentation">
          <span className="mcp-remote-label">{group.label}</span>
          <div className="mcp-remote-mode-grid" role="presentation">
            {group.options.map((option) => {
              const selected = mode === option.id;
              const address = detectedAddress(option.id, remote);
              return (
                <button
                  key={option.id}
                  type="button"
                  role="radio"
                  aria-checked={selected}
                  disabled={busy}
                  className={`mcp-remote-mode-btn${selected ? " active" : ""}`}
                  onClick={() => onSelectMode(option.id)}
                >
                  <span className="mcp-remote-mode-name">
                    {option.label}
                    {selected && <Icons.check />}
                  </span>
                  <span className="mcp-remote-mode-hint">{option.hint}</span>
                  {address && <code className="mcp-remote-mode-addr" data-tip={address}>{address}</code>}
                </button>
              );
            })}
          </div>
        </div>
      ))}
    </div>
  );
}

function addressLabel(remote: RemoteMCPStatus): string {
  if (remote.mode === "lan") return "Local network MCP URL";
  if (remote.mode === "tailscale_serve") return "Tailnet MCP URL";
  if (remote.mode === "local") return remote.publicUrl ? "Reverse-proxy MCP URL" : "Local MCP URL";
  return "Public HTTPS MCP URL";
}

function addressNote(remote: RemoteMCPStatus): string {
  switch (remote.mode) {
    case "lan":
      return `For computers on the same network. This is plain HTTP, so use Tailscale on Wi-Fi you don’t trust. If a computer can’t connect, allow Resonant through ${byPlatform("the macOS firewall", "Windows Firewall")}.`;
    case "tailscale_serve":
      return remote.tailscaleIp
        ? `For devices signed in to your tailnet. ${byPlatform("This Mac", "This PC")} is ${remote.tailscaleIp}.`
        : "For devices signed in to your tailnet.";
    case "local":
      return `Listens on localhost (127.0.0.1) on ${thisDevice()}. Only apps here can reach it directly; if you configure a custom URL or reverse proxy, that proxy controls external reachability. To share directly with other computers, choose Tailscale Serve or Local network.`;
    case "cloudflare_quick":
      return "Reachable from anywhere. The address changes each time the tunnel restarts.";
    case "tailscale_funnel":
    case "cloudflare_named":
      return `Reachable from anywhere while ${thisDevice()} is awake and online.`;
  }
}

/** In Local network mode the same port also answers on the Tailscale IP. */
function tailscaleIpUrl(remote: RemoteMCPStatus): string | null {
  if (remote.mode !== "lan" || !remote.tailscaleRunning) return null;
  if (!remote.tailscaleIp || remote.port === null) return null;
  const url = `http://${remote.tailscaleIp}:${remote.port}/mcp`;
  return url === remote.activeUrl ? null : url;
}

interface AddressesProps {
  remote: RemoteMCPStatus;
  copiedKey: string | null;
  onCopy: (key: string, value: string) => void;
}

export function MCPRemoteAddresses({ remote, copiedKey, onCopy }: AddressesProps) {
  const overTailscale = tailscaleIpUrl(remote);
  return (
    <div className="mcp-remote-field">
      <span className="mcp-remote-label">{addressLabel(remote)}</span>
      <div className="mcp-remote-urlbox">
        <code>{remote.activeUrl}</code>
        <MCPRemoteCopyButton
          copied={copiedKey === "active-url"}
          label="Copy MCP URL"
          onCopy={() => onCopy("active-url", remote.activeUrl)}
        />
      </div>
      {overTailscale && (
        <>
          <span className="mcp-remote-label">From your tailnet</span>
          <div className="mcp-remote-urlbox">
            <code>{overTailscale}</code>
            <MCPRemoteCopyButton
              copied={copiedKey === "tailscale-url"}
              label="Copy Tailscale IP URL"
              onCopy={() => onCopy("tailscale-url", overTailscale)}
            />
          </div>
        </>
      )}
      <p className="mcp-remote-hint">{addressNote(remote)}</p>
    </div>
  );
}

export function remoteDescription(): string {
  return `Let AI agents on your other computers, a server or in the cloud search your Resonant vault on ${thisDevice()}. Each connection needs your API key or a sign-in you approve.`;
}
