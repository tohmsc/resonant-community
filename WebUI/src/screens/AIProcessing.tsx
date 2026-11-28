import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { Switch } from "@base-ui/react/switch";
import {
  call,
  type AIBYOKProvider,
  type AIEngineResolution,
  type AIProcessingMode,
  type AIStatus,
  type AITestResult,
  type AIUpdate,
  type LocalAIPreset,
} from "../bridge";
import { Icons } from "../components/Icons";
import { SettingsHead } from "./Settings";
import "../screens.css";

// Settings › AI & Processing: one engine choice for dictation cleanup and for
// Meetings & Ask, what each resolves to right now, and the setup for every
// engine (Apple Intelligence, a Claude / Codex CLI, a local server, your own key).

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

const MODES: { id: AIProcessingMode; label: string; hint: string }[] = [
  { id: "auto", label: "Auto (Recommended)", hint: "Uses the strongest engine you’ve set up: your key, then a local server, then Apple Intelligence." },
  { id: "apple", label: "Apple Intelligence", hint: "Apple’s on-device model. Private, fast, nothing to set up." },
  { id: "local_ai", label: "Local AI", hint: "A model you run yourself in Ollama or LM Studio." },
  { id: "byok", label: "API Key (BYOK)", hint: "Anthropic, OpenAI or OpenRouter, billed to your own key." },
  { id: "cli", label: "Claude Code CLI", hint: "Your Claude plan through Claude Code in zero-tool mode. Meetings & Ask only." },
  { id: "offline", label: "Built-in only", hint: "No model. Built-in punctuation and keyword answers with citations." },
];

const PROVIDERS: { id: AIBYOKProvider; label: string; keyPlaceholder: string }[] = [
  { id: "anthropic", label: "Anthropic", keyPlaceholder: "sk-ant-…" },
  { id: "openai", label: "OpenAI", keyPlaceholder: "sk-…" },
  { id: "openrouter", label: "OpenRouter", keyPlaceholder: "sk-or-…" },
  { id: "custom", label: "Custom (OpenAI-compatible)", keyPlaceholder: "API key" },
];

const PRESETS: { id: LocalAIPreset; label: string }[] = [
  { id: "ollama", label: "Ollama" },
  { id: "lm_studio", label: "LM Studio" },
  { id: "custom", label: "Custom" },
];

export function AIProcessingScreen({ onBack, onOpenMCP }: { onBack?: () => void; onOpenMCP: () => void }) {
  const [s, setS] = useState<AIStatus | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [test, setTest] = useState<AITestResult | null>(null);
  const seq = useRef(0);
  const testSeq = useRef(0);

  const load = useCallback(async (busyKey?: string) => {
    const n = ++seq.current;
    if (busyKey) setBusy(busyKey);
    try {
      const r = await call("ai.status");
      if (n === seq.current) {
        setS(r);
        setError(null);
      }
    } catch (e) {
      if (n === seq.current) setError(errorText(e));
    } finally {
      if (busyKey) setBusy((b) => (b === busyKey ? null : b));
    }
  }, []);
  useEffect(() => { void load(); }, [load]);

  /** Sends a patch; the reply is the resolved status, so "Active right now" follows every change. */
  const update = useCallback(async (patch: AIUpdate, key = "update") => {
    const n = ++seq.current;
    testSeq.current += 1;
    setTest(null);
    setError(null);
    setBusy(key);
    try {
      const next = await call("ai.update", patch);
      if (n === seq.current) setS(next);
      return true;
    } catch (e) {
      if (n === seq.current) setError(errorText(e));
      return false;
    } finally {
      setBusy((b) => (b === key ? null : b));
    }
  }, []);

  const clearKey = async (target: "byok" | "local_ai") => {
    const n = ++seq.current;
    testSeq.current += 1;
    setTest(null);
    const key = `clear-${target}`;
    setBusy(key);
    setError(null);
    try {
      const next = await call("ai.clearKey", { target });
      if (n === seq.current) setS(next);
    } catch (e) {
      if (n === seq.current) setError(errorText(e));
    } finally {
      setBusy((b) => (b === key ? null : b));
    }
  };

  const runTest = async () => {
    const t = ++testSeq.current;
    setBusy("test");
    setTest(null);
    try {
      const res = await call("ai.test");
      if (t !== testSeq.current) return;
      setTest(res);
      // A test can find a local server that just started: refresh status without overriding newer edits.
      await load();
    } catch (e) {
      if (t === testSeq.current) {
        setTest({ ok: false, engine: "", latencyMs: 0, models: [], message: errorText(e) });
      }
    } finally {
      setBusy((b) => (b === "test" ? null : b));
    }
  };

  const mode = MODES.find((m) => m.id === s?.mode) ?? MODES[0]!;
  const provider = PROVIDERS.find((p) => p.id === s?.byok.provider) ?? PROVIDERS[0]!;
  const claudeFound = s?.cli.detected.find((d) => d.id === "claude");

  return (
    <section className="col set-page ai-page">
      <SettingsHead
        title="AI & Processing"
        sub="What tidies your dictations and answers questions about your meetings. Stays on this Mac unless you add an API key, a remote URL, or Claude Code CLI."
        onBack={onBack}
      />

      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={() => void load()}>Retry</button>
        </div>
      )}

      <div className="set-body">
        {/* ── mode & live status ─────────────────────────────────────── */}
        <div className="set-card">
          <span className="eyebrow">Processing</span>
          <div className="set">
            <div>
              <b>Mode</b>
              <small>{mode.hint}</small>
            </div>
            <Select
              label="Processing mode"
              value={s?.mode ?? "auto"}
              disabled={!s}
              onChange={(v) => { setTest(null); void update({ mode: v as AIProcessingMode }, "mode"); }}
              options={MODES.map((m) => ({ value: m.id, label: m.label }))}
            />
          </div>

          <div className="set set-stack">
            <div className="ai-now" aria-live="polite" aria-busy={!s}>
              <span className="ai-now-h">Active right now</span>
              <NowRow
                task="Dictation cleanup"
                r={s ? (s.dictationCleanupEnabled ? s.resolvedDictation : { engineId: "off", label: "Off", detail: "Dictations paste as transcribed." }) : null}
              />
              <NowRow task="Meetings & Ask" r={s?.resolvedMeetings ?? null} />
            </div>
          </div>

          <div className="set">
            <div>
              <b>Clean up dictations with AI</b>
              <small>Fixes punctuation, filler words and formatting before pasting.</small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.dictationCleanupEnabled)}
              disabled={!s}
              onCheckedChange={(v) => {
                setS((prev) => (prev ? { ...prev, dictationCleanupEnabled: v } : prev));
                void update({ dictationCleanupEnabled: v }, "cleanup");
              }}
              aria-label="Clean up dictations with AI"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>

          <div className="set set-stack">
            <div className="ai-test-row">
              <div>
                <b>Test connection</b>
                <small>Sends a one-word ping to the engine Meetings &amp; Ask use.</small>
              </div>
              <button className="btn s sm" type="button" disabled={!s || busy === "test"} onClick={runTest}>
                {busy === "test" ? <><span className="ai-spin" aria-hidden="true" />Testing…</> : "Test connection"}
              </button>
            </div>
            {/* A stable live region: rendered empty first so each result is announced. */}
            <div className="ai-test-live" role="status">{test && <TestResult r={test} />}</div>
          </div>
        </div>

        {/* ── 1. Apple Intelligence ─────────────────────────────────── */}
        <div className="set-card">
          <span className="eyebrow">Apple Intelligence</span>
          <div className="set">
            <div>
              <b>On-device model</b>
              <small>
                {s && !s.appleIntelligence.available && s.appleIntelligence.reason
                  ? s.appleIntelligence.reason
                  : "Runs privately on Apple Silicon. Auto uses it whenever nothing stronger is set up."}
              </small>
            </div>
            {s && (s.appleIntelligence.available
              ? <span className="set-badge on"><span className="set-dot" aria-hidden="true" />Ready on this Mac</span>
              : <span className="set-badge"><span className="set-dot" aria-hidden="true" />Unavailable</span>)}
          </div>
        </div>

        {/* ── 2. Your plan & local AI ───────────────────────────────── */}
        <div className="set-card">
          <span className="eyebrow">Your plan &amp; local AI</span>

          <h2 className="ai-sub">Claude Code CLI</h2>
          <ul className="ai-clis" aria-label="CLIs on this Mac">
            <li className={claudeFound ? "" : "off"}>
              <span className="ai-cli-w">
                <b>Claude Code</b>
                <small className="mono">
                  {claudeFound
                    ? `${claudeFound.path} · zero-tool single-turn mode`
                    : s ? "`claude` not on your PATH" : "Checking…"}
                </small>
              </span>
              {s && (claudeFound
                ? <span className="set-badge on"><span className="set-dot" aria-hidden="true" />Found</span>
                : <span className="set-badge">Not found</span>)}
            </li>
          </ul>
          <div className="set">
            <div>
              <b>Use in Auto mode for Meetings &amp; Ask</b>
              <small>Uses your Claude plan instead of Apple Intelligence in zero-tool mode. Never for dictation, so dictation stays instant.</small>
            </div>
            <Switch.Root
              className="sw"
              checked={Boolean(s?.useCLIInAuto)}
              disabled={!s || !claudeFound}
              onCheckedChange={(v) => {
                setS((prev) => (prev ? { ...prev, useCLIInAuto: v } : prev));
                void update({ useCLIInAuto: v }, "cliAuto");
              }}
              aria-label="Use Claude Code CLI in Auto mode for Meetings & Ask"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>
          <div className="set">
            <div>
              <b>Chat with your transcripts</b>
              <small>Claude Desktop, ChatGPT, Codex and Cursor can search your meetings and dictations via MCP.</small>
            </div>
            <button className="btn g sm ai-mcp" type="button" onClick={onOpenMCP}>
              <Icons.mcpLogo size={13} />AI apps (MCP)<Icons.chev />
            </button>
          </div>

          <h2 className="ai-sub ai-sub-gap">Local AI server</h2>
          <div className="set">
            <div>
              <b>Server</b>
              <small>
                {!s ? "Checking…"
                  : s.localAI.reachable ? `Running · ${s.localAI.detectedModels.length} model${s.localAI.detectedModels.length === 1 ? "" : "s"}`
                  : "Not running. Start Ollama or LM Studio, then refresh."}
              </small>
            </div>
            <Seg
              label="Local AI preset"
              value={s?.localAI.preset ?? "ollama"}
              disabled={!s}
              onChange={(v) => void update({ localAIPreset: v as LocalAIPreset }, "preset")}
              options={PRESETS.map((p) => ({ value: p.id, label: p.label }))}
            />
          </div>
          <div className="set">
            <div>
              <b>Endpoint URL</b>
              <small>OpenAI-compatible. localhost, or any https:// URL.</small>
            </div>
            <TextSetting
              label="Endpoint URL"
              value={s?.localAI.endpointUrl ?? ""}
              disabled={!s}
              mono
              onCommit={(v) => update({ localAIEndpointUrl: v }, "endpoint")}
            />
          </div>
          <div className="set">
            <div>
              <b>Model</b>
              <small>{s?.localAI.detectedModels.length ? "Models your server has pulled." : "Refresh to list the models your server has pulled."}</small>
            </div>
            <span className="ai-ctl">
              {s && s.localAI.detectedModels.length > 0 ? (
                <Select
                  label="Local model"
                  value={s.localAI.model}
                  onChange={(v) => void update({ localAIModel: v }, "model")}
                  options={[
                    { value: "", label: `First available (${s.localAI.detectedModels[0]})` },
                    ...(!s.localAI.model || s.localAI.detectedModels.includes(s.localAI.model) ? [] : [{ value: s.localAI.model, label: `${s.localAI.model} (not found)` }]),
                    ...s.localAI.detectedModels.map((m) => ({ value: m, label: m })),
                  ]}
                />
              ) : (
                <TextSetting
                  label="Local model"
                  value={s?.localAI.model ?? ""}
                  placeholder={s?.localAI.preset === "ollama" ? "llama3.2" : "local-model"}
                  disabled={!s}
                  mono
                  narrow
                  onCommit={(v) => update({ localAIModel: v }, "model")}
                />
              )}
              <button
                className="btn g sm icon ai-refresh"
                type="button"
                aria-label="Refresh models"
                title="Refresh models"
                disabled={!s || busy === "refresh"}
                onClick={() => void load("refresh")}
              >
                <span className={busy === "refresh" ? "ai-spin" : "ai-refresh-ic"} aria-hidden="true"><RefreshIcon /></span>
              </button>
            </span>
          </div>
          <div className="set">
            <div>
              <b>API key <span className="ai-opt">optional</span></b>
              <small>Only if your server asks for one. Kept in your Keychain.</small>
            </div>
            <KeySetting
              label="Local AI API key"
              hasKey={Boolean(s?.localAI.hasKey)}
              hint={s?.localAI.keyHint ?? null}
              placeholder="Bearer token"
              disabled={!s}
              busy={busy === "localKey" || busy === "clear-local_ai"}
              onSave={(k) => update({ localAIApiKey: k }, "localKey")}
              onRemove={() => clearKey("local_ai")}
            />
          </div>
        </div>

        {/* ── 3. Bring your own key ─────────────────────────────────── */}
        <div className="set-card">
          <span className="eyebrow">Bring your own key</span>
          <div className="set">
            <div>
              <b>Provider</b>
              <small>Requests go from this Mac straight to the provider.</small>
            </div>
            <Select
              label="Provider"
              value={s?.byok.provider ?? "anthropic"}
              disabled={!s}
              onChange={(v) => void update({ byokProvider: v as AIBYOKProvider }, "provider")}
              options={PROVIDERS.map((p) => ({ value: p.id, label: p.label }))}
            />
          </div>
          <div className="set">
            <div>
              <b>Model</b>
              <small>{s?.byok.defaultModel ? <>Leave empty for <span className="mono">{s.byok.defaultModel}</span>.</> : "The model name your endpoint serves."}</small>
            </div>
            <TextSetting
              label="Model"
              value={s?.byok.model ?? ""}
              placeholder={s?.byok.defaultModel || "model-name"}
              disabled={!s}
              mono
              onCommit={(v) => update({ byokModel: v }, "byokModel")}
            />
          </div>
          {s?.byok.provider === "custom" && (
            <div className="set">
              <div>
                <b>Base URL</b>
                <small>An OpenAI-compatible /v1 endpoint over https://.</small>
              </div>
              <TextSetting
                label="Base URL"
                value={s.byok.baseUrl}
                placeholder="https://api.example.com/v1"
                mono
                onCommit={(v) => update({ byokBaseUrl: v }, "byokBase")}
              />
            </div>
          )}
          <div className="set">
            <div>
              <b>API key</b>
              <small>Kept in your Keychain. Resonant never shows it again.</small>
            </div>
            <KeySetting
              label={`${provider.label} API key`}
              hasKey={Boolean(s?.byok.hasKey)}
              hint={s?.byok.keyHint ?? null}
              placeholder={provider.keyPlaceholder}
              disabled={!s}
              busy={busy === "byokKey" || busy === "clear-byok"}
              onSave={(k) => update({ byokApiKey: k }, "byokKey")}
              onRemove={() => clearKey("byok")}
            />
          </div>
        </div>
      </div>
    </section>
  );
}

// ── pieces ────────────────────────────────────────────────────────────────

function NowRow({ task, r }: { task: string; r: AIEngineResolution | null }) {
  const quiet = !r || r.engineId === "offline" || r.engineId === "off";
  return (
    <div className="ai-now-row">
      <span className="ai-now-task">{task}</span>
      <span className="ai-now-w">
        <b className={quiet ? "quiet" : ""}>
          <span className={"ai-now-dot" + (quiet ? " hollow" : "")} aria-hidden="true" />
          {r?.label ?? "…"}
        </b>
        {r && <small>{r.detail}</small>}
      </span>
    </div>
  );
}

function TestResult({ r }: { r: AITestResult }) {
  return (
    <div className={"ai-test" + (r.ok ? "" : " err")}>
      <div className="ai-test-top">
        {r.ok ? <Icons.check /> : <Icons.x />}
        {r.ok ? <b>{r.engine}</b> : <b>Couldn’t connect</b>}
        {r.ok && <span className="ai-test-ms">{r.latencyMs.toLocaleString()} ms</span>}
      </div>
      <p>{r.message}</p>
      {r.ok && r.models.length > 0 && (
        <ul className="ai-models" aria-label="Models found">
          {r.models.map((m) => <li key={m}>{m}</li>)}
        </ul>
      )}
    </div>
  );
}

function Select({ label, value, options, disabled, onChange }: {
  label: string; value: string; options: { value: string; label: string }[]; disabled?: boolean; onChange: (v: string) => void;
}) {
  return (
    <span className="set-select-wrap">
      <select className="set-select" aria-label={label} value={value} disabled={disabled} onChange={(e) => onChange(e.target.value)}>
        {options.map((o) => <option key={o.value} value={o.value}>{o.label}</option>)}
      </select>
      <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
    </span>
  );
}

function Seg({ label, value, options, disabled, onChange }: {
  label: string; value: string; options: { value: string; label: string }[]; disabled?: boolean; onChange: (v: string) => void;
}) {
  return (
    <div className="set-seg" role="group" aria-label={label}>
      {options.map((o) => (
        <button key={o.value} type="button" className="set-seg-btn" aria-pressed={value === o.value} disabled={disabled} onClick={() => value !== o.value && onChange(o.value)}>
          {o.label}
        </button>
      ))}
    </div>
  );
}

/** A text field that saves on Enter or blur, and only when it changed. Esc puts it back. */
function TextSetting({ label, value, placeholder, disabled, mono, narrow, onCommit }: {
  label: string; value: string; placeholder?: string; disabled?: boolean; mono?: boolean; narrow?: boolean;
  onCommit: (v: string) => Promise<boolean>;
}) {
  const [draft, setDraft] = useState(value);
  const [invalid, setInvalid] = useState(false);
  useEffect(() => { setDraft(value); setInvalid(false); }, [value]);
  const commit = async () => {
    if (draft.trim() === value.trim()) return;
    const ok = await onCommit(draft.trim());
    setInvalid(!ok);
  };
  return (
    <input
      className={"ai-input" + (mono ? " mono" : "") + (narrow ? " narrow" : "")}
      aria-label={label}
      aria-invalid={invalid || undefined}
      value={draft}
      placeholder={placeholder}
      disabled={disabled}
      spellCheck={false}
      autoCorrect="off"
      autoCapitalize="off"
      onChange={(e) => setDraft(e.target.value)}
      onBlur={commit}
      onKeyDown={(e) => {
        if (e.key === "Enter") { e.preventDefault(); (e.target as HTMLInputElement).blur(); }
        if (e.key === "Escape") { e.stopPropagation(); setDraft(value); setInvalid(false); }
      }}
    />
  );
}

/** A Keychain key: masked hint and Remove once saved, a password field and Save before. */
function KeySetting({ label, hasKey, hint, placeholder, disabled, busy, onSave, onRemove }: {
  label: string; hasKey: boolean; hint: string | null; placeholder: string; disabled?: boolean; busy?: boolean;
  onSave: (k: string) => Promise<boolean>; onRemove: () => void;
}) {
  const [draft, setDraft] = useState("");
  const [replacing, setReplacing] = useState(false);
  const [empty, setEmpty] = useState(false);
  const input = useRef<HTMLInputElement>(null);
  useEffect(() => { if (!hasKey) setReplacing(false); }, [hasKey]);
  useEffect(() => { if (replacing) input.current?.focus(); }, [replacing]);
  const save = async () => {
    // Validate on submit: an empty Save points back at the field instead of doing nothing.
    if (!draft.trim()) { setEmpty(true); input.current?.focus(); return; }
    setEmpty(false);
    if (await onSave(draft.trim())) { setDraft(""); setReplacing(false); }
  };

  if (hasKey && !replacing) {
    return (
      <span className="ai-ctl">
        <span className="ai-key-saved" title="Stored in your Keychain">
          <KeyIcon />
          <span className="mono">{hint ?? "••••"}</span>
        </span>
        <button className="btn g sm" type="button" disabled={disabled || busy} onClick={() => setReplacing(true)}>Replace</button>
        <button className="btn g sm ai-rm" type="button" disabled={disabled || busy} onClick={onRemove}>Remove</button>
      </span>
    );
  }
  return (
    <form className="ai-ctl" onSubmit={(e) => { e.preventDefault(); void save(); }}>
      <input
        ref={input}
        className="ai-input mono narrow"
        type="password"
        name={label}
        aria-label={label}
        aria-invalid={empty || undefined}
        value={draft}
        placeholder={placeholder}
        disabled={disabled}
        autoComplete="off"
        spellCheck={false}
        onChange={(e) => { setDraft(e.target.value); if (empty) setEmpty(false); }}
        onKeyDown={(e) => { if (e.key === "Escape" && replacing) { e.stopPropagation(); setDraft(""); setReplacing(false); } }}
      />
      {replacing && <button className="btn g sm" type="button" onClick={() => { setDraft(""); setReplacing(false); setEmpty(false); }}>Cancel</button>}
      <button className="btn s sm" type="submit" disabled={disabled || busy}>{busy ? "Saving…" : "Save"}</button>
    </form>
  );
}

function RefreshIcon(): ReactNode {
  return (
    <svg className="ico" viewBox="0 0 16 16" width={14} height={14} fill="none" stroke="currentColor" strokeWidth={1.4} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d="M13 8a5 5 0 1 1-1.5-3.55M13 2.5v2.8h-2.8" />
    </svg>
  );
}

function KeyIcon(): ReactNode {
  return (
    <svg className="ico" viewBox="0 0 16 16" width={12} height={12} fill="none" stroke="currentColor" strokeWidth={1.4} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <circle cx="5.5" cy="10.5" r="3" /><path d="m7.6 8.4 5.4-5.4M11 5l1.6 1.6M9.6 6.4l1.2 1.2" />
    </svg>
  );
}
