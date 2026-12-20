import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { Dialog } from "@base-ui/react/dialog";
import { Switch } from "@base-ui/react/switch";
import { Tabs } from "@base-ui/react/tabs";
import { call, onPush, type ClientLaunchResult, type MCPCheck, type MCPClientState, type MCPStatus } from "../bridge";
import { AppLogo } from "./AppLogo";
import { Icons } from "./Icons";
import { BotLogo, botPng } from "./BrandLogos";
import { MCPRemoteSection } from "./MCPRemoteSection";
import "../screens.css";
import "./mcp-extra.css";
import { byPlatform, thisDevice } from "../platform";

const KNOWN_CLIENTS = ["Claude Code", "Claude Desktop", "Codex", "Cursor", "Windsurf"];

/** Problems first, then working, then the ones you add by hand. */
const ORDER: Record<MCPClientState, number> = { serverFailed: 0, wrongPath: 1, notRegistered: 2, ok: 3, disabled: 4, manual: 5, notInstalled: 6 };

/** Claude Code and Claude Desktop lead the list; everyone else keeps their order. */
const PINNED: Record<string, number> = { "claude-code": 0, "Claude Code": 0, "claude-desktop": 1, "Claude Desktop": 1 };
const pinRank = (r: { id: string; name: string }) => PINNED[r.id] ?? PINNED[r.name] ?? 2;

/** Ids with a glyph in BrandLogos but no bundled PNG. */
const GLYPH_ONLY = new Set(["grok"]);

type LaunchNote = { id: string; ok: boolean; text: string };

function launchText(r: ClientLaunchResult): string {
  if (r.message?.trim()) return r.message.trim();
  if (!r.opened) return `Couldn’t open ${r.clientName}`;
  return r.copiedToClipboard ? `Opened ${r.clientName} · prompt copied` : `Opened ${r.clientName}`;
}

/** Apps without their own Mac app borrow their maker's logo. */
const LOGO_ALIAS: Record<string, string> = {
  "Claude Code": "Claude", "ChatGPT": "Codex", "VS Code": "Visual Studio Code",
};
const logoName = (name: string) => LOGO_ALIAS[name] ?? name;

type ClientRow = { id: string; name: string; bundleId?: string; installed: boolean; auto: boolean; configPath?: string | null; manualHint?: string | null; supportsDeepLink?: boolean; i: number };

const checkedLabel = (iso: string) => new Date(iso).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });

type SnippetTab = "json" | "claude" | "codex";

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

function useCopiedState() {
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const timerRef = useRef<number | null>(null);

  useEffect(() => {
    return () => {
      if (timerRef.current !== null) window.clearTimeout(timerRef.current);
    };
  }, []);

  const copy = useCallback(async (key: string, text: string) => {
    if (!text) return;
    try {
      const res = await call("clipboard.write", { text });
      if (!res?.ok) return;
      setCopiedKey(key);
      if (timerRef.current !== null) window.clearTimeout(timerRef.current);
      timerRef.current = window.setTimeout(() => {
        setCopiedKey((curr) => (curr === key ? null : curr));
      }, 1800);
    } catch {
      // ignore clipboard write failure
    }
  }, []);

  return { copiedKey, copy };
}

export function MCPSetupContent({ active = true, title }: { active?: boolean; title?: ReactNode }) {
  const [status, setStatus] = useState<MCPStatus | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [tab, setTab] = useState<SnippetTab>("json");
  const { copiedKey, copy } = useCopiedState();
  const [check, setCheck] = useState<MCPCheck | null>(null);
  const [checking, setChecking] = useState(false);

  // Refresh = re-register every installed client, then start the server the
  // way a client would and ask for its tools, so "Working" means working.
  const runCheck = useCallback(async () => {
    setChecking(true);
    try {
      setCheck(await call("mcp.check"));
      setStatus(await call("mcp.status"));
      setError(null);
    } catch (e) {
      setError(errorText(e));
    } finally {
      setChecking(false);
    }
  }, []);

  // "Set up" on one row touches only that app's config.
  const setUpOne = useCallback(async (id: string) => {
    setChecking(true);
    try {
      setCheck(await call("mcp.register", { id }));
      setStatus(await call("mcp.status"));
      setError(null);
    } catch (e) {
      setError(errorText(e));
    } finally {
      setChecking(false);
    }
  }, []);

  const load = useCallback(() => {
    return call("mcp.status")
      .then((s) => {
        setStatus(s);
        setError(null);
      })
      .catch((e) => setError(errorText(e)));
  }, []);

  // Check once each time the setup opens.
  useEffect(() => { if (active) void runCheck(); }, [active, runCheck]);

  useEffect(() => {
    if (!active) return;
    load();
    return onPush((e) => {
      if (e.name === "mcp.changed") {
        if (e.payload) setStatus(e.payload);
        else load();
      }
    });
  }, [active, load]);

  const toggleEnabled = async (enabled: boolean) => {
    setBusy(true);
    setError(null);
    setStatus((prev) => (prev ? { ...prev, enabled } : prev));
    try {
      const next = await call("mcp.setEnabled", { enabled });
      setStatus(next);
      // Registration finishes in the background; check once it has.
      setTimeout(() => void runCheck(), 600);
    } catch (e) {
      setError(errorText(e));
      load();
    } finally {
      setBusy(false);
    }
  };

  const registered = new Set(status?.registeredClients ?? []);
  const installedNames = status?.installedClients ? new Set(status.installedClients) : null;
  const latest = check ?? status?.lastCheck ?? null;
  const checks = new Map((latest?.clients ?? []).map((c) => [c.name, c]));
  const rows: ClientRow[] = status?.clients?.length
    ? status.clients.map((c, i) => ({ id: c.id, name: c.name, bundleId: c.bundleIds[0], installed: c.installed, auto: c.auto, configPath: c.configPath, manualHint: c.manualHint, supportsDeepLink: c.supportsDeepLink, i }))
    : (status?.knownClients?.length ? status.knownClients : KNOWN_CLIENTS).map((name, i) => ({ id: name, name, installed: installedNames ? installedNames.has(name) : true, auto: true, i }));
  const stateOf = (r: ClientRow): MCPClientState => {
    const c = checks.get(r.name);
    if (c) return c.state;
    if (!r.installed) return "notInstalled";
    if (!r.auto) return "manual";
    return registered.has(r.name) ? "ok" : "notRegistered";
  };
  const withState = rows.map((r) => ({ ...r, state: stateOf(r) }));
  const onMac = withState.filter((r) => r.state !== "notInstalled").sort((a, b) => pinRank(a) - pinRank(b) || ORDER[a.state] - ORDER[b.state] || a.i - b.i);
  const elsewhere = withState.filter((r) => r.state === "notInstalled");
  const [showAll, setShowAll] = useState(false);
  const [howFor, setHowFor] = useState<string | null>(null);
  const [launching, setLaunching] = useState<string | null>(null);
  const [note, setNote] = useState<LaunchNote | null>(null);
  const noteTimer = useRef<number | null>(null);
  useEffect(() => () => { if (noteTimer.current !== null) window.clearTimeout(noteTimer.current); }, []);

  // Open / chat: deep link, app or CLI, whichever Swift can reach.
  const openClient = async (r: ClientRow) => {
    setLaunching(r.id);
    let next: LaunchNote;
    try {
      const res = await call("mcp.openClient", { id: r.id });
      next = { id: r.id, ok: res.opened, text: launchText(res) };
    } catch (e) {
      next = { id: r.id, ok: false, text: errorText(e) };
    } finally {
      setLaunching(null);
    }
    setNote(next);
    if (noteTimer.current !== null) window.clearTimeout(noteTimer.current);
    noteTimer.current = window.setTimeout(() => setNote((n) => (n === next ? null : n)), 2500);
  };


  const snippets: { id: SnippetTab; label: string; hint: string; code: string }[] = [
    {
      id: "json",
      label: "MCP JSON",
      hint: "Claude Desktop, Cursor, or Windsurf config",
      code: status?.configJson ?? "",
    },
    {
      id: "claude",
      label: "Claude Code CLI",
      hint: "Run once in your terminal",
      code: status?.claudeCliCommand ?? "",
    },
    {
      id: "codex",
      label: "Codex TOML",
      hint: "Add to ~/.codex/config.toml",
      code: status?.codexToml ?? "",
    },
  ];

  const off = status ? !status.enabled : false;
  const fix = onMac.filter((r) => ["notRegistered", "wrongPath"].includes(r.state)).length;
  const refreshTip = checking ? "Checking…" : latest ? `Checked ${checkedLabel(latest.checkedAt)}` : "Check connections";

  const row = (r: (typeof withState)[number], faded = false) => {
    const c = checks.get(r.name);
    const pending = checking && !c && r.auto && !faded;
    const open = howFor === r.id;
    const isRex = r.id === "rex";
    const canOpen = !faded && r.state !== "serverFailed";
    const rowNote = note?.id === r.id ? note : null;
    return (
      <li key={r.id} className={"mcp-row s-" + r.state + (faded ? " faded" : "") + (open ? " open" : "")}>
        <ClientLogo id={r.id} name={r.name} bundleId={r.bundleId} />
        <span className="mcp-row-name">
          {r.name}
          {rowNote && <small className={"mcp-launch-note" + (rowNote.ok ? "" : " bad")} role="status">{rowNote.text}</small>}
        </span>
        <span className="mcp-row-end">
          {canOpen && (
            <button
              className="mcp-row-btn mcp-open"
              type="button"
              onClick={() => void openClient(r)}
              disabled={launching !== null}
              aria-label={`Open ${r.name}`}
              title={r.supportsDeepLink ? `Open a chat in ${r.name}` : `Open ${r.name}`}
            >
              <Icons.chat />{launching === r.id ? "Opening…" : r.supportsDeepLink ? "Chat" : "Open"}
            </button>
          )}
          {off ? null
            : isRex ? <button className="mcp-row-btn" type="button" aria-expanded={open} onClick={() => setHowFor(open ? null : r.id)}>How</button>
            : faded ? null
            : pending ? <span className="mcp-row-note">…</span>
            : r.state === "ok" ? <span className="mcp-row-ok" title="Ready: set up, and Resonant answers"><Icons.check /></span>
            : r.state === "manual" ? <button className="mcp-row-btn" type="button" aria-expanded={open} onClick={() => setHowFor(open ? null : r.id)}>How</button>
            : r.state === "notRegistered" || r.state === "wrongPath" ? <button className="mcp-row-btn" type="button" title={c?.detail} onClick={() => void setUpOne(r.id)} disabled={checking || off}>Set up</button>
            : r.state === "serverFailed" ? <span className="mcp-row-note bad" title={c?.detail}>Not responding</span>
            : r.state === "disabled" ? <span className="mcp-row-note" title={c?.detail}>Off</span>
            : null}
        </span>
        {open && isRex && (
          <div className="mcp-row-how">
            <RexHow scriptPath={status?.scriptPath ?? null} copiedKey={copiedKey} copy={copy} />
          </div>
        )}
        {open && !isRex && (
          <div className="mcp-row-how">
            <p>{c?.state === "manual" && r.auto ? c.detail : r.manualHint ?? "Add a local (stdio) MCP server in its settings with this command."}</p>
            <button className="btn s sm" type="button" onClick={() => copy(`how:${r.id}`, status?.scriptPath ?? "")} disabled={!status?.scriptPath}>
              {copiedKey === `how:${r.id}` ? <><Icons.check />Copied</> : <><Icons.copy />Copy command</>}
            </button>
          </div>
        )}
      </li>
    );
  };

  return (
    <div className="mcp-block">
      <div className="mcp-bar">
        {title ?? <span className="mcp-bar-l">Let AI apps search Resonant</span>}
        <span className="mcp-bar-r">
          <button className="mcp-icon-btn" type="button" onClick={() => void runCheck()} disabled={checking || !status || off} aria-label={`Refresh. ${refreshTip}`} data-tip={refreshTip}>
            <span className={"mcp-refresh-ic" + (checking ? " spin" : "")}><RefreshGlyph /></span>
          </button>
          <Switch.Root className="sw" checked={!!status?.enabled} disabled={!status || busy} onCheckedChange={toggleEnabled} aria-label="Let AI apps search Resonant">
            <Switch.Thumb className="sw-th" />
          </Switch.Root>
        </span>
      </div>

      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={load}>Retry</button>
        </div>
      )}
      {!off && latest && !latest.serverOK && (
        <p className="mcp-alert" role="alert"><span className="mcp-light bad" aria-hidden="true" />{latest.serverDetail}</p>
      )}
      {!off && fix > 1 && (
        <p className="mcp-alert"><span className="mcp-light warn" aria-hidden="true" />{fix} apps aren't set up yet.
          <button className="mcp-link" type="button" onClick={() => void runCheck()} disabled={checking}>Set up all</button></p>
      )}

      {off && <p className="mcp-empty">Off. Turn it on and Resonant adds itself to these apps.</p>}
      {onMac.length === 0 ? (
        <p className="mcp-empty">No AI apps on {thisDevice()} yet.</p>
      ) : (
        <ul className="mcp-list" aria-busy={checking}>{onMac.map((r) => row(r))}</ul>
      )}

      {elsewhere.length > 0 && (
        <div className="mcp-more">
          <button className="mcp-link" type="button" aria-expanded={showAll} onClick={() => setShowAll((v) => !v)}>
            {showAll ? "Hide other apps" : `${elsewhere.length} other apps Resonant works with`}
          </button>
          {showAll && <ul className="mcp-list">{elsewhere.map((r) => row(r, true))}</ul>}
        </div>
      )}

      <MCPRemoteSection active={active} />

      <details className="mcp-manual">
        <summary className="mcp-link">Manual setup</summary>
        <div className="mcp-manual-body">
          <div className="mcp-path">
            <span title={status?.scriptPath ?? undefined}>{status?.scriptPath ?? "Turn this on to install the command"}</span>
            {status?.scriptPath && (
              <button className="btn g sm mcp-copy" type="button" onClick={() => copy("path", status.scriptPath ?? "")}>
                {copiedKey === "path" ? <><Icons.check />Copied</> : <><Icons.copy />Copy</>}
              </button>
            )}
          </div>
          <Tabs.Root value={tab} onValueChange={(v) => setTab(v as SnippetTab)}>
            <Tabs.List className="tabs mcp-tabs">
              {snippets.map((sn) => <Tabs.Tab key={sn.id} className="tab" value={sn.id}>{sn.label}</Tabs.Tab>)}
              <Tabs.Indicator className="tab-ind" />
            </Tabs.List>
            {snippets.map((sn) => (
              <Tabs.Panel key={sn.id} value={sn.id} className="mcp-tab-panel">
                <div className="mcp-code-head">
                  <span className="mcp-code-hint">{sn.hint}</span>
                  <button className="btn s sm mcp-copy" type="button" disabled={!sn.code} onClick={() => copy(sn.id, sn.code)}>
                    {copiedKey === sn.id ? <><Icons.check />Copied</> : <><Icons.copy />Copy</>}
                  </button>
                </div>
                <pre className="mcp-pre" tabIndex={0} role="region" aria-label={`${sn.label} config`}><code>{sn.code || "Loading…"}</code></pre>
              </Tabs.Panel>
            ))}
          </Tabs.Root>
        </div>
      </details>
    </div>
  );
}

/** Rex (superlogical.com/rex) is a terminal that runs agents in its panes and has no MCP settings of
 *  its own, so the setup is the pane agent's own command, at user scope so it works in every folder. */
type RexAgent = "claude" | "codex";
/** Windows serves MCP from the app's own exe, and npm's PowerShell shims swallow a bare `--`. */
export function rexCommand(agent: RexAgent, scriptPath: string | null): string {
  const path = scriptPath?.includes(" ") ? `"${scriptPath}"` : scriptPath;
  return path ? `${agent === "claude" ? "claude mcp add -s user" : "codex mcp add"} resonant ${byPlatform(`-- ${path}`, `"--" ${path} --mcp`)}` : "";
}
function RexHow({ scriptPath, copiedKey, copy }: { scriptPath: string | null; copiedKey: string | null; copy: (key: string, text: string) => void }) {
  const [agent, setAgent] = useState<RexAgent>("claude");
  const [cmd, key] = [rexCommand(agent, scriptPath), `rex:${agent}`];
  return (
    <>
      <p>Agents in Rex use their own setup. Run this once in any Rex pane.</p>
      <div className="set-seg" role="group" aria-label="Agent in Rex">
        <button type="button" className="set-seg-btn" aria-pressed={agent === "claude"} onClick={() => setAgent("claude")}>Claude Code</button>
        <button type="button" className="set-seg-btn" aria-pressed={agent === "codex"} onClick={() => setAgent("codex")}>Codex</button>
      </div>
      <div className="mcp-rex-cmd mcp-rex-inline">
        <code>{cmd || "Turn this on to install the command"}</code>
        <button className="btn g sm mcp-copy" type="button" disabled={!cmd} onClick={() => copy(key, cmd)}>
          {copiedKey === key ? <><Icons.check />Copied</> : <><Icons.copy />Copy</>}
        </button>
      </div>
    </>
  );
}

/** The app's official icon, bundled; brand glyph as a fallback. */
const MONO = new Set(["codex", "cline", "zed", "pi", "kilo-code", "continue", "anythingllm", "void", "goose"]);
function ClientLogo({ id, name, bundleId }: { id: string; name: string; bundleId?: string }) {
  const src = botPng(id);
  return (
    <span className={"mcp-logo" + (MONO.has(id) || GLYPH_ONLY.has(id) ? " mono" : "")} aria-hidden="true">
      {src ? <img src={src} width={24} height={24} alt="" draggable={false} />
        : GLYPH_ONLY.has(id) ? <BotLogo id={id} name={name} size={20} />
        : <AppLogo source={{ bundleId, appName: logoName(name) }} size={24} />}
    </span>
  );
}

function RefreshGlyph() {
  return (
    <svg className="ico" viewBox="0 0 16 16" width={13} height={13} fill="none" stroke="currentColor"
      strokeWidth={1.5} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d="M13 8a5 5 0 1 1-1.5-3.55M13 2.5v3h-3" />
    </svg>
  );
}

export function MCPModal({ open, onOpenChange }: { open: boolean; onOpenChange: (open: boolean) => void }) {
  const popupRef = useRef<HTMLDivElement>(null);

  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Backdrop className="scrim" />
        <Dialog.Popup
          className="mcp-dlg"
          ref={popupRef}
          initialFocus={(type) => (type === "keyboard" ? true : popupRef.current)}
        >
          <div className="mcp-head">
            <div>
              <Dialog.Title className="h2 sm">Connect AI apps (MCP)</Dialog.Title>
              <Dialog.Description className="mcp-sub">
                Let AI apps search your Resonant vault over a local connection or a remote HTTPS URL for cloud agents. Anything an app reads may be sent to its AI servers.
              </Dialog.Description>
            </div>
            <Dialog.Close className="btn g sm icon" aria-label="Close">
              <Icons.x />
            </Dialog.Close>
          </div>

          <MCPSetupContent active={open} />

          <div className="dlg-a">
            <Dialog.Close className="btn g">Done</Dialog.Close>
          </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
