import { useCallback, useEffect, useState } from "react";
import { call, onPush, type VaultInfo } from "../bridge";
import { Icons } from "../components/Icons";
import "../screens.css";

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

function PlugGlyph() {
  return (
    <svg className="ico" viewBox="0 0 16 16" width={15} height={15} fill="none" stroke="currentColor"
      strokeWidth={1.4} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d="M6 2.5v3M10 2.5v3M4.5 5.5h7v2a3.5 3.5 0 0 1-7 0v-2ZM8 11v2.5" />
    </svg>
  );
}

export function VaultScreen({
  onOpenImport,
  onOpenMcp,
  onOpenSettings,
}: {
  onOpenImport: () => void;
  onOpenMcp: () => void;
  onOpenSettings: () => void;
}) {
  const [info, setInfo] = useState<VaultInfo | null>(null);
  const [error, setError] = useState<string | null>(null);

  const load = useCallback(() => {
    return call("vault.info")
      .then((res) => {
        setInfo(res);
        setError(null);
      })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    load();
    return onPush((e) => {
      if (e.name === "feed.changed") {
        load();
      } else if (e.name === "mcp.changed") {
        if (e.payload) {
          const mcp = e.payload;
          setInfo((prev) => (prev ? { ...prev, mcpEnabled: mcp.enabled, mcpActive: mcp.active } : prev));
        } else {
          load();
        }
      }
    });
  }, [load]);

  const reveal = async () => {
    setError(null);
    try {
      await call("vault.reveal");
    } catch (e) {
      setError(errorText(e));
    }
  };

  const openClassicVault = async () => {
    setError(null);
    try {
      await call("app.openLegacy", { tab: "vault" });
    } catch (e) {
      setError(errorText(e));
    }
  };

  const retentionText = !info
    ? "—"
    : info.historyRetentionDays <= 0
      ? "Keep forever"
      : `${info.historyRetentionDays} days`;

  const mcpLabel = !info ? "Checking…" : info.mcpActive ? "Active" : info.mcpEnabled ? "Enabled" : "Off";

  return (
    <section className="col">
      <div className="scr-head">
        <div className="scr-head-main">
          <h1>Vault</h1>
          <p className="scr-sub">
            Your dictations, meetings, and voice memos are stored locally on this Mac.
          </p>
        </div>
      </div>

      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={load}>Retry</button>
        </div>
      )}

      <div className="vault-grid">
        <div className="vault-stat">
          <div className="vault-stat-top">
            <span className="eyebrow">Dictations</span>
            <Icons.dictation />
          </div>
          <span className="vault-stat-num">{info ? info.dictationCount.toLocaleString() : "—"}</span>
        </div>

        <div className="vault-stat">
          <div className="vault-stat-top">
            <span className="eyebrow">Meetings</span>
            <Icons.meeting />
          </div>
          <span className="vault-stat-num">{info ? info.meetingCount.toLocaleString() : "—"}</span>
        </div>

        <div className="vault-stat">
          <div className="vault-stat-top">
            <span className="eyebrow">Memos</span>
            <Icons.memo />
          </div>
          <span className="vault-stat-num">{info ? info.memoCount.toLocaleString() : "—"}</span>
        </div>
      </div>

      <div className="vault-stack">
        <div className="set-card">
          <span className="eyebrow">Workspace Location</span>
          <div className="vault-path-row">
            <span className="vault-path">{info?.workspacePath ?? "Loading…"}</span>
            <button className="btn s sm" type="button" disabled={!info} onClick={reveal}>
              <Icons.folder />
              Reveal in Finder
            </button>
          </div>

          <div className="vault-meta">
            <div className="vault-meta-cell">
              <small>History retention</small>
              <b>{retentionText}</b>
            </div>
            <div className="vault-meta-cell">
              <small>Local AI (MCP)</small>
              <span className={"set-badge" + (info?.mcpActive ? " on" : "")}>
                <span className="set-dot" aria-hidden="true" />
                {mcpLabel}
              </span>
            </div>
          </div>
        </div>

        <div>
          <div className="group-h eyebrow"><span>Quick actions</span></div>
          <div className="vault-actions">
            <button type="button" className="vault-action" onClick={onOpenImport}>
              <span className="vault-action-ico"><Icons.download /></span>
              <span className="vault-action-w">
                <b>Import from…</b>
                <small>Bring in history from other apps</small>
              </span>
              <span className="vault-action-chev"><Icons.chev /></span>
            </button>

            <button type="button" className="vault-action" onClick={onOpenMcp}>
              <span className="vault-action-ico"><PlugGlyph /></span>
              <span className="vault-action-w">
                <b>Connect Local AI (MCP)</b>
                <small>Claude Code, Codex, Cursor, Windsurf</small>
              </span>
              <span className="vault-action-chev"><Icons.chev /></span>
            </button>

            <button type="button" className="vault-action" onClick={onOpenSettings}>
              <span className="vault-action-ico"><Icons.gear /></span>
              <span className="vault-action-w">
                <b>Open Settings</b>
                <small>Hotkeys, audio, memos, and meetings</small>
              </span>
              <span className="vault-action-chev"><Icons.chev /></span>
            </button>

            <button type="button" className="vault-action" onClick={openClassicVault}>
              <span className="vault-action-ico"><Icons.space /></span>
              <span className="vault-action-w">
                <b>Browse Classic Vault</b>
                <small>Open the legacy vault browser window</small>
              </span>
              <span className="vault-action-chev"><Icons.chev /></span>
            </button>
          </div>
        </div>
      </div>
    </section>
  );
}
