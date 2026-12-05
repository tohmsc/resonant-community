import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { Switch } from "@base-ui/react/switch";
import {
  call,
  type AIBYOKProvider,
  type AIEngineResolution,
  type AIProcessingMode,
  type AIStatus,
  type AISubscriptionCLI,
  type AITestResult,
  type AIUpdate,
  type DetectedCLI,
  type LocalAIPreset,
} from "../bridge";
import { Icons } from "../components/Icons";
import { notifyAIChanged } from "../components/AIStatusPill";
import { ProviderLogo } from "../components/BrandLogos";
import { SettingsHead } from "./Settings";
import { byPlatform, isWindowsPlatform, thisDevice } from "../platform";
import "../screens.css";
import "./ai-processing.css";
import { SettingsSection } from "../components/SettingsLayout";

// Settings › AI & Processing: who handles dictation cleanup and who handles
// Meetings & Ask right now, one mode choice, and setup for each engine behind
// a disclosure (Apple Intelligence, your Claude Code subscription, Local AI,
// your own API key).

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

type ModeSpec = { id: AIProcessingMode; label: string; hint: string; logo: () => ReactNode };
const ALL_MODES: ModeSpec[] = [
  { id: "auto", label: "Auto", hint: "Uses your API key, then Local AI, then any connected subscription CLI, then Apple Intelligence.", logo: () => <span className="aip-glyph"><Icons.target /></span> },
  { id: "apple", label: "Apple Intelligence", hint: "Built into macOS. Private, fast, nothing to set up.", logo: () => <ProviderLogo id="apple-intelligence" size={18} /> },
  { id: "cli", label: "Subscription CLI", hint: "Uses your signed-in Claude Code, Codex CLI (ChatGPT), or Gemini CLI for meetings & Ask. Dictation stays instant.", logo: () => <span className="aip-logo-pair"><ProviderLogo id="claude-code" size={14} /><ProviderLogo id="codex" size={14} /><ProviderLogo id="gemini" size={14} /></span> },
  { id: "local_ai", label: "Local AI", hint: "A model you run yourself in Ollama or LM Studio.", logo: () => <span className="aip-logo-pair"><ProviderLogo id="ollama" size={15} /><ProviderLogo id="lmstudio" size={15} /></span> },
  { id: "byok", label: "Your API key", hint: "Anthropic, OpenAI, Google Gemini or OpenRouter, billed to your own account.", logo: () => <ProviderLogo id="gemini" size={18} /> },
  { id: "offline", label: "Built-in only", hint: "No AI model. Basic punctuation and keyword answers, fully offline.", logo: () => <span className="aip-glyph"><Icons.cpu /></span> },
];

/** Apple Intelligence is macOS-only: Windows shows the other five, and Auto's hint drops it. */
function modesForPlatform(): ModeSpec[] {
  if (!isWindowsPlatform()) return ALL_MODES;
  return ALL_MODES
    .filter((m) => m.id !== "apple")
    .map((m) => (m.id === "auto" ? { ...m, hint: "Uses your API key, then Local AI, then any connected subscription CLI." } : m));
}
const MODES = modesForPlatform();

const PROVIDERS: { id: AIBYOKProvider; label: string; short: string; keyPlaceholder: string }[] = [
  { id: "anthropic", label: "Anthropic", short: "Anthropic", keyPlaceholder: "sk-ant-…" },
  { id: "openai", label: "OpenAI", short: "OpenAI", keyPlaceholder: "sk-…" },
  { id: "gemini", label: "Google Gemini", short: "Gemini", keyPlaceholder: "AIza…" },
  { id: "openrouter", label: "OpenRouter", short: "OpenRouter", keyPlaceholder: "sk-or-…" },
  { id: "custom", label: "Custom (OpenAI-compatible)", short: "Custom", keyPlaceholder: "API key" },
];

const CLI_SPECS: { id: Exclude<AISubscriptionCLI, "auto">; label: string; short: string; logo: string }[] = [
  { id: "claude", label: "Claude Code", short: "Claude", logo: "claude-code" },
  { id: "codex", label: "Codex CLI (ChatGPT)", short: "Codex", logo: "codex" },
  { id: "gemini", label: "Gemini CLI", short: "Gemini", logo: "gemini" },
];

function resolveSelectedCLI(s: AIStatus | null): DetectedCLI | null {
  if (!s) return null;
  const list = s.cli.detected;
  if (s.cli.preferred !== "auto") {
    return list.find((d) => d.id === s.cli.preferred) ?? null;
  }
  for (const id of ["claude", "codex", "gemini"]) {
    const hit = list.find((d) => d.id === id);
    if (hit) return hit;
  }
  return list[0] ?? null;
}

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
      notifyAIChanged();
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
      notifyAIChanged();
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

  const provider = PROVIDERS.find((p) => p.id === s?.byok.provider) ?? PROVIDERS[0]!;
  const detectedCLIs = s?.cli.detected ?? [];
  const activeCLI = resolveSelectedCLI(s);

  // Progressive disclosure: a setup section opens on its own when its mode is picked.
  const [openSections, setOpenSections] = useState<Set<SetupSection>>(new Set());
  const lastMode = useRef<AIProcessingMode | null>(null);
  useEffect(() => {
    if (!s || s.mode === lastMode.current) return;
    lastMode.current = s.mode;
    const sec = SECTION_FOR_MODE[s.mode];
    if (sec) setOpenSections((prev) => (prev.has(sec) ? prev : new Set(prev).add(sec)));
  }, [s]);
  const toggleSection = (id: SetupSection) =>
    setOpenSections((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id); else next.add(id);
      return next;
    });

  const pickMode = (m: AIProcessingMode) => {
    if (!s || s.mode === m) return;
    setTest(null);
    setS((prev) => (prev ? { ...prev, mode: m } : prev));
    void update({ mode: m }, "mode");
  };

  const dictationResolved: AIEngineResolution | null = s
    ? (s.dictationCleanupEnabled ? s.resolvedDictation : { engineId: "off", label: "Off", detail: "Dictations paste exactly as transcribed." })
    : null;

  return (
    <section className="col set-page ai-page">
      <SettingsHead
        title="AI & Notes"
        sub={"Who tidies your dictations, and who writes meeting notes and answers Ask. Everything stays on " + thisDevice() + " unless you add an API key, a remote server, or a connected subscription CLI."}
        onBack={onBack}
      />

      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={() => void load()}>Retry</button>
        </div>
      )}

      <div className="set-body">
        {/* ── who handles what, right now ───────────────────────────── */}
        <SettingsSection
          id="sec-notes-ask-engine"
          title="Who handles what"
          description="The engine behind dictation cleanup, and the Notes & Ask engine for meetings, right now."
          bare
        >
          <div className="aip-who" aria-live="polite" aria-busy={!s}>
            <WhoCard task="Dictation cleanup" r={dictationResolved} s={s} />
            <WhoCard task="Notes & Ask" r={s?.resolvedMeetings ?? null} s={s} />
          </div>
        </SettingsSection>

        {/* ── mode ───────────────────────────────────────────────────── */}
        <SettingsSection title="Processing mode" description="Where AI runs. Auto picks the best engine you have set up.">
          <ModePicker value={s?.mode ?? "auto"} disabled={!s} onChange={pickMode} s={s} />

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
                <small>Sends a one-word ping to whoever handles Meetings &amp; Ask.</small>
              </div>
              <button className="btn s sm" type="button" disabled={!s || busy === "test"} onClick={runTest}>
                {busy === "test" ? <><span className="ai-spin" aria-hidden="true" />Testing…</> : "Test connection"}
              </button>
            </div>
            {/* A stable live region: rendered empty first so each result is announced. */}
            <div className="ai-test-live" role="status">{test && <TestResult r={test} />}</div>
          </div>
        </SettingsSection>

        {/* ── setup, one section per engine ─────────────────────────── */}
        <SettingsSection title="Set up" description="Connect an engine. Open one to add a key, a server or a CLI." cardClassName="aip-setup">

          {!isWindowsPlatform() && <div className="aip-row">
            <span className="aip-logo" aria-hidden="true"><ProviderLogo id="apple-intelligence" size={20} /></span>
            <span className="aip-row-w">
              <b>Apple Intelligence</b>
              <small>
                {s && !s.appleIntelligence.available && s.appleIntelligence.reason
                  ? s.appleIntelligence.reason
                  : "Built into macOS and runs privately on Apple Silicon. Nothing to set up."}
              </small>
            </span>
            {s && (s.appleIntelligence.available
              ? <span className="set-badge on"><span className="set-dot" aria-hidden="true" />Ready</span>
              : <span className="set-badge"><span className="set-dot" aria-hidden="true" />Unavailable</span>)}
          </div>}

          <Disclosure
            id="cli"
            open={openSections.has("cli")}
            onToggle={toggleSection}
            logo={<ProviderLogo id={activeCLI?.id === "gemini" ? "gemini" : activeCLI?.id === "codex" ? "codex" : "claude-code"} size={20} />}
            title="Subscription CLIs (Claude, Codex, Gemini)"
            summary={detectedCLIs.length
              ? `${detectedCLIs.map((c) => c.name).join(" · ")} · Meetings & Ask only`
              : s
                ? "Claude Code, Codex CLI, or Gemini CLI not detected"
                : "Checking…"}
            status={s && (detectedCLIs.length > 0
              ? <span className="set-badge on"><span className="set-dot" aria-hidden="true" />{detectedCLIs.length} found</span>
              : <span className="set-badge">Not found</span>)}
          >
            <p className="aip-plain">
              Uses your signed-in Claude Code, Codex (ChatGPT), or Gemini CLI subscription in an isolated session for Meetings &amp; Ask. Dictation never waits on a CLI.
            </p>
            <div className="aip-cli-grid" role="list" aria-label="Detected subscription CLIs">
              {CLI_SPECS.map((spec) => {
                const hit = detectedCLIs.find((d) => d.id === spec.id);
                return (
                  <span
                    key={spec.id}
                    role="listitem"
                    className={"aip-cli-chip" + (hit ? " on" : "")}
                    data-tip={hit ? `Installed at ${hit.path}` : `${spec.label} not found on PATH`}
                  >
                    <ProviderLogo id={spec.logo} size={14} />
                    <span>{spec.short}</span>
                    <span className={"set-dot" + (hit ? " on" : "")} aria-hidden="true" />
                    <small>{hit ? "Ready" : "Missing"}</small>
                  </span>
                );
              })}
            </div>
            <div className="set">
              <div>
                <b>Preferred CLI</b>
                <small>{activeCLI ? `Using ${activeCLI.name} at ${activeCLI.path}` : "Pick Auto or choose a specific installed CLI."}</small>
              </div>
              <Seg
                label="Preferred subscription CLI"
                value={s?.cli.preferred ?? "auto"}
                disabled={!s}
                onChange={(v) => void update({ preferredCLI: v as AISubscriptionCLI }, "preferredCLI")}
                options={[
                  { value: "auto", label: "Auto" },
                  ...CLI_SPECS.map((c) => ({ value: c.id, label: c.short })),
                ]}
              />
            </div>
            <div className="set">
              <div>
                <b>Use subscription CLI in Auto mode</b>
                <small>When Auto is on, Meetings &amp; Ask use a connected subscription CLI if BYOK and Local AI aren’t active.</small>
              </div>
              <Switch.Root
                className="sw"
                checked={Boolean(s?.useCLIInAuto)}
                disabled={!s}
                onCheckedChange={(v) => {
                  setS((prev) => (prev ? { ...prev, useCLIInAuto: v } : prev));
                  void update({ useCLIInAuto: v }, "cliAuto");
                }}
                aria-label="Use subscription CLI in Auto mode for Meetings & Ask"
              >
                <Switch.Thumb className="sw-th" />
              </Switch.Root>
            </div>
            <div className="set">
              <div>
                <b>Chat with your transcripts</b>
                <small>Claude Desktop, ChatGPT, Codex and Cursor can search your meetings and dictations.</small>
              </div>
              <button className="btn g sm ai-mcp" type="button" onClick={onOpenMCP}>
                <Icons.mcpLogo size={13} />AI apps<Icons.chev />
              </button>
            </div>
          </Disclosure>

          <Disclosure
            id="local_ai"
            open={openSections.has("local_ai")}
            onToggle={toggleSection}
            logo={<span className="aip-logo-pair"><ProviderLogo id="ollama" size={16} /><ProviderLogo id="lmstudio" size={16} /></span>}
            title="Local AI"
            summary={!s ? "Checking…"
              : s.localAI.reachable ? `${presetLabel(s.localAI.preset)} running · ${s.localAI.detectedModels.length} model${s.localAI.detectedModels.length === 1 ? "" : "s"}`
              : `Ollama or LM Studio on ${thisDevice()} — not running`}
            status={s && (s.localAI.reachable
              ? <span className="set-badge on"><span className="set-dot" aria-hidden="true" />Running</span>
              : <span className="set-badge">Off</span>)}
          >
            <p className="aip-plain">A model you run yourself. Free, private, and as capable as the model you pull.</p>
            <div className="set">
              <div>
                <b>App</b>
                <small>Start it, then refresh the model list below.</small>
              </div>
              <Seg
                label="Local AI app"
                value={s?.localAI.preset ?? "ollama"}
                disabled={!s}
                onChange={(v) => void update({ localAIPreset: v as LocalAIPreset }, "preset")}
                options={PRESETS.map((p) => ({ value: p.id, label: p.label }))}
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
            <details className="aip-adv">
              <summary>Advanced</summary>
              <div className="set">
                <div>
                  <b>Server address</b>
                  <small>OpenAI-compatible. localhost, or any https:// URL.</small>
                </div>
                <TextSetting
                  label="Server address"
                  value={s?.localAI.endpointUrl ?? ""}
                  disabled={!s}
                  mono
                  onCommit={(v) => update({ localAIEndpointUrl: v }, "endpoint")}
                />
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
            </details>
          </Disclosure>

          <Disclosure
            id="byok"
            open={openSections.has("byok")}
            onToggle={toggleSection}
            logo={<ProviderLogo id={providerLogoId(s?.byok.provider ?? "anthropic")} size={20} />}
            title="Your own API key"
            summary={s?.byok.hasKey ? `${provider.label} key saved · billed to your account` : "Anthropic, OpenAI, Google Gemini or OpenRouter"}
            status={s && (s.byok.hasKey
              ? <span className="set-badge on"><span className="set-dot" aria-hidden="true" />Key saved</span>
              : <span className="set-badge">No key</span>)}
          >
            <p className="aip-plain">Requests go from {thisDevice()} straight to the provider. Your key stays in {byPlatform("your Keychain", "encrypted local storage (Windows DPAPI)")}.</p>
            <div className="set">
              <div>
                <b>Provider</b>
                <small>Who you have an account with.</small>
              </div>
              <div className="aip-providers" role="radiogroup" aria-label="Provider">
                {PROVIDERS.map((p) => {
                  const on = (s?.byok.provider ?? "anthropic") === p.id;
                  return (
                    <button
                      key={p.id}
                      type="button"
                      role="radio"
                      aria-checked={on}
                      className="aip-prov"
                      disabled={!s}
                      onClick={() => !on && void update({ byokProvider: p.id }, "provider")}
                    >
                      <ProviderLogo id={providerLogoId(p.id)} size={14} />
                      {p.short}
                    </button>
                  );
                })}
              </div>
            </div>
            <div className="set">
              <div>
                <b>API key</b>
                <small>Resonant never shows it again.</small>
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
            <details className="aip-adv" open={s?.byok.provider === "custom" || undefined}>
              <summary>Advanced</summary>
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
            </details>
          </Disclosure>
        </SettingsSection>
      </div>
    </section>
  );
}

// ── pieces ────────────────────────────────────────────────────────────────

type SetupSection = "cli" | "local_ai" | "byok";
const SECTION_FOR_MODE: Partial<Record<AIProcessingMode, SetupSection>> = { cli: "cli", local_ai: "local_ai", byok: "byok" };

const presetLabel = (p: LocalAIPreset) => PRESETS.find((x) => x.id === p)?.label ?? "Local server";

function providerLogoId(p: AIBYOKProvider): string {
  return p === "anthropic"
    ? "anthropic"
    : p === "openai"
      ? "openai"
      : p === "gemini"
        ? "gemini"
        : p === "openrouter"
          ? "openrouter"
          : "custom";
}

/** Plain-English attribution for a resolved engine: logo, who it is, where it runs. */
function describeEngine(r: AIEngineResolution, s: AIStatus | null): { logo: ReactNode; kind: string } {
  switch (r.engineId) {
    case "apple": return { logo: <ProviderLogo id="apple-intelligence" size={22} />, kind: "On-device macOS system AI" };
    case "cli": {
      const cli = resolveSelectedCLI(s);
      const cliLogo = cli?.id === "gemini" ? "gemini" : cli?.id === "codex" ? "codex" : "claude-code";
      return { logo: <ProviderLogo id={cliLogo} size={22} />, kind: `${cli?.name ?? "Subscription CLI"} · isolated local session` };
    }
    case "local_ai": return {
      logo: <ProviderLogo id={s?.localAI.preset === "lm_studio" ? "lmstudio" : "ollama"} size={22} />,
      kind: `Local AI · ${s ? presetLabel(s.localAI.preset) : "your own server"}`,
    };
    case "byok": {
      const p = PROVIDERS.find((x) => x.id === s?.byok.provider);
      return { logo: <ProviderLogo id={providerLogoId(s?.byok.provider ?? "anthropic")} size={22} />, kind: `Your API key · ${p?.label ?? "provider"}, billed to you` };
    }
    case "off": return { logo: <span className="aip-glyph"><Icons.x /></span>, kind: "Turned off" };
    default: return { logo: <span className="aip-glyph"><Icons.cpu /></span>, kind: "Built-in, offline · no AI model" };
  }
}

function WhoCard({ task, r, s }: { task: string; r: AIEngineResolution | null; s: AIStatus | null }) {
  const d = r ? describeEngine(r, s) : null;
  const quiet = !r || r.engineId === "offline" || r.engineId === "off";
  return (
    <div className={"aip-who-card" + (quiet ? " quiet" : "")}>
      <span className="aip-who-h">{task}</span>
      <div className="aip-who-main">
        <span className="aip-who-logo" aria-hidden="true">{d?.logo ?? <span className="aip-glyph" />}</span>
        <span className="aip-who-w">
          <b>{r?.label ?? "Checking…"}</b>
          <small className="aip-who-kind">{d?.kind ?? " "}</small>
        </span>
      </div>
      {r && <small className="aip-who-detail">{r.detail}</small>}
    </div>
  );
}

/** The mode as logo'd option cards with radio semantics: arrows move, Space/Enter pick. */
function ModePicker({ value, disabled, onChange, s }: { value: AIProcessingMode; disabled?: boolean; onChange: (m: AIProcessingMode) => void; s: AIStatus | null }) {
  const refs = useRef<(HTMLButtonElement | null)[]>([]);
  const idx = Math.max(0, MODES.findIndex((m) => m.id === value));
  const move = (to: number) => {
    const n = (to + MODES.length) % MODES.length;
    refs.current[n]?.focus();
    onChange(MODES[n]!.id);
  };
  return (
    <div
      className="aip-modes"
      role="radiogroup"
      aria-label="Processing mode"
      onKeyDown={(e) => {
        if (disabled) return;
        if (e.key === "ArrowRight" || e.key === "ArrowDown") { e.preventDefault(); move(idx + 1); }
        else if (e.key === "ArrowLeft" || e.key === "ArrowUp") { e.preventDefault(); move(idx - 1); }
      }}
    >
      {MODES.map((m, i) => {
        const on = m.id === value;
        const note = modeNote(m.id, s);
        return (
          <button
            key={m.id}
            ref={(el) => { refs.current[i] = el; }}
            type="button"
            role="radio"
            aria-checked={on}
            tabIndex={on ? 0 : -1}
            disabled={disabled}
            className="aip-mode"
            onClick={() => onChange(m.id)}
          >
            <span className="aip-mode-top">
              <span className="aip-mode-logo" aria-hidden="true">{m.logo()}</span>
              <b>{m.label}</b>
              {m.id === "auto" && <span className="aip-rec">Recommended</span>}
              <span className="aip-radio" aria-hidden="true" />
            </span>
            <small>{m.hint}</small>
            {note && <small className="aip-mode-note">{note}</small>}
          </button>
        );
      })}
    </div>
  );
}

/** What a mode still needs, so a pick never silently falls back. */
function modeNote(m: AIProcessingMode, s: AIStatus | null): string | null {
  if (!s) return null;
  if (m === "apple" && !s.appleIntelligence.available) return `Not available on ${thisDevice()}`;
  if (m === "cli" && s.cli.detected.length === 0) return "Install Claude Code, Codex CLI, or Gemini CLI first";
  if (m === "local_ai" && !s.localAI.reachable) return "Start Ollama or LM Studio";
  if (m === "byok" && !s.byok.hasKey) return "Add a key below";
  return null;
}

/** A setup section: one summary line, details behind a button. */
function Disclosure({ id, open, onToggle, logo, title, summary, status, children }: {
  id: SetupSection; open: boolean; onToggle: (id: SetupSection) => void;
  logo: ReactNode; title: string; summary: string; status?: ReactNode; children: ReactNode;
}) {
  const bodyId = `aip-sec-${id}`;
  return (
    <div className={"aip-sec" + (open ? " open" : "")}>
      <button type="button" className="aip-row aip-sec-h" aria-expanded={open} aria-controls={bodyId} onClick={() => onToggle(id)}>
        <span className="aip-logo" aria-hidden="true">{logo}</span>
        <span className="aip-row-w">
          <b>{title}</b>
          <small>{summary}</small>
        </span>
        {status}
        <span className="aip-chev" aria-hidden="true"><Icons.chevDown /></span>
      </button>
      {open && <div className="aip-sec-body" id={bodyId}>{children}</div>}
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
