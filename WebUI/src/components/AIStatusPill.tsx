import { useCallback, useEffect, useRef, useState } from "react";
import {
  call,
  type AIEngineResolution,
  type AIProcessingMode,
  type AIStatus,
  type AISubscriptionCLI,
  type AIUpdate,
} from "../bridge";
import { createBridgeCache } from "../bridgeCache";
import { isWindowsPlatform } from "../platform";
import { ProviderLogo } from "./BrandLogos";
import { Icons } from "./Icons";
import "./ai-status.css";

const AI_CHANGED_EVENT = "resonant:ai-changed";
const AI_STATUS_CACHE_TTL_MS = 5_000;
const aiStatusCache = createBridgeCache<AIStatus>(AI_STATUS_CACHE_TTL_MS);

function fetchAIStatusCached(force = false): Promise<AIStatus> {
  return aiStatusCache.fetch(force, () => call("ai.status", force ? { forceRefresh: true } : undefined));
}

export function notifyAIChanged(): void {
  aiStatusCache.invalidate();
  window.dispatchEvent(new CustomEvent(AI_CHANGED_EVENT));
}

export function useAIStatus(enabled = true) {
  const [status, setStatus] = useState<AIStatus | null>(() => (enabled ? aiStatusCache.peek() : null));
  const [loading, setLoading] = useState(enabled && !aiStatusCache.peek());
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const seqRef = useRef(0);

  const refresh = useCallback(async (force = false) => {
    if (!enabled) return;
    const seq = ++seqRef.current;
    try {
      const next = await fetchAIStatusCached(force);
      if (seq === seqRef.current) {
        setStatus(next);
        setError(null);
      }
    } catch (e) {
      if (seq === seqRef.current) {
        setError(e instanceof Error ? e.message : String(e));
      }
    } finally {
      if (seq === seqRef.current) setLoading(false);
    }
  }, [enabled]);

  useEffect(() => {
    if (!enabled) {
      setLoading(false);
      return;
    }
    void refresh(false);
    const onChanged = () => void refresh(true);
    window.addEventListener(AI_CHANGED_EVENT, onChanged);
    return () => {
      window.removeEventListener(AI_CHANGED_EVENT, onChanged);
    };
  }, [enabled, refresh]);

  const switchAI = useCallback(async (patch: AIUpdate) => {
    const seq = ++seqRef.current;
    setBusy(true);
    setError(null);
    try {
      const next = await call("ai.update", patch);
      aiStatusCache.prime(next);
      if (seq === seqRef.current) setStatus(next);
      window.dispatchEvent(new CustomEvent(AI_CHANGED_EVENT));
      return next;
    } catch (e) {
      if (seq === seqRef.current) {
        setError(e instanceof Error ? e.message : String(e));
      }
      return null;
    } finally {
      if (seq === seqRef.current) setBusy(false);
    }
  }, []);

  return { status, loading, busy, error, refresh: () => refresh(true), switchAI };
}

export function engineLogoIdFromInfo(engineId?: string | null, label?: string | null, status?: AIStatus | null): string {
  const low = (label ?? "").toLowerCase();
  if (engineId === "apple" || low.includes("apple intelligence")) return "apple-intelligence";
  if (engineId === "cli" || low.includes("subscription") || low.includes("claude code") || low.includes("codex") || low.includes("gemini cli")) {
    if (low.includes("codex")) return "codex";
    if (low.includes("gemini")) return "gemini";
    if (low.includes("claude")) return "claude-code";
    const pref = status?.cli?.preferred;
    if (pref === "codex") return "codex";
    if (pref === "gemini") return "gemini";
    return "claude-code";
  }
  if (engineId === "local_ai" || low.includes("ollama") || low.includes("lm studio") || low.includes("local ai")) {
    if (low.includes("lm studio") || status?.localAI?.preset === "lm_studio") return "lmstudio";
    return "ollama";
  }
  if (engineId === "byok" || low.includes("anthropic") || low.includes("openai") || low.includes("gemini") || low.includes("openrouter")) {
    const provider = status?.byok?.provider;
    if (low.includes("gemini") || provider === "gemini") return "gemini";
    if (low.includes("openai") || provider === "openai") return "openai";
    if (low.includes("openrouter") || provider === "openrouter") return "openrouter";
    if (low.includes("anthropic") || provider === "anthropic") return "anthropic";
    return "custom";
  }
  return "builtin";
}

function compactEngineName(label: string): string {
  return label
    .replace(/\s*\(Subscription\)$/i, "")
    .replace(/\s*\(On-device\)$/i, "")
    .trim();
}

export function AIStatusPill({
  task = "meetings",
  compact = false,
  readOnly = false,
  overrideLabel = null,
  overrideEngineId = null,
  onOpenSettings,
  className = "",
}: {
  task?: "meetings" | "dictation";
  compact?: boolean;
  readOnly?: boolean;
  overrideLabel?: string | null;
  overrideEngineId?: string | null;
  onOpenSettings?: () => void;
  className?: string;
}) {
  const { status, busy, error, switchAI } = useAIStatus(!readOnly);
  const [open, setOpen] = useState(false);
  const wrapRef = useRef<HTMLSpanElement>(null);

  const resolved: AIEngineResolution | null = status
    ? (task === "dictation" ? status.resolvedDictation : status.resolvedMeetings) ?? null
    : null;

  const detectedCLIs = status?.cli?.detected ?? [];
  const preferredCLI = status?.cli?.preferred ?? "auto";
  const byokProvider = status?.byok?.provider;
  const localModels = status?.localAI?.detectedModels ?? [];

  const effectiveId = overrideEngineId ?? resolved?.engineId ?? null;
  const effectiveLabel = overrideLabel ?? resolved?.label ?? (status ? "Built-in offline" : "Checking AI…");
  const isFallbackOnly = effectiveId === "offline" || effectiveId === "apple";
  const dotClass = busy ? "busy" : effectiveId === "offline" ? "warn" : isFallbackOnly ? "warn" : "ready";
  const logoId = engineLogoIdFromInfo(effectiveId, effectiveLabel, status);
  const displayLabel = compact ? compactEngineName(effectiveLabel) : effectiveLabel;

  useEffect(() => {
    if (!open) return;
    const onDown = (e: PointerEvent) => {
      if (wrapRef.current && !wrapRef.current.contains(e.target as Node)) setOpen(false);
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") setOpen(false);
    };
    document.addEventListener("pointerdown", onDown);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      document.removeEventListener("keydown", onKey);
    };
  }, [open]);

  const modes: { id: AIProcessingMode; label: string; logo: string; note: string }[] = [
    { id: "auto", label: "Auto (Best connected)", logo: "gemini", note: status?.useCLIInAuto ? "API key · Local AI · Subscription CLI" : "API key · Local AI · On-device" },
    {
      id: "cli",
      label: "Subscription CLI",
      logo: detectedCLIs[0]?.id === "gemini" ? "gemini" : detectedCLIs[0]?.id === "codex" ? "codex" : "claude-code",
      note: detectedCLIs.length ? detectedCLIs.map((c) => c.name).join(" · ") : "Claude Code, Codex, or Gemini CLI",
    },
    {
      id: "byok",
      label: "API key (BYOK)",
      logo: byokProvider === "gemini" ? "gemini" : byokProvider ?? "anthropic",
      note: status?.byok?.hasKey && byokProvider ? `${byokProvider} configured` : "Add Gemini, Anthropic, or OpenAI key",
    },
    {
      id: "local_ai",
      label: "Local AI",
      logo: status?.localAI?.preset === "lm_studio" ? "lmstudio" : "ollama",
      note: status?.localAI?.reachable ? `${localModels.length} local model(s)` : "Ollama or LM Studio",
    },
    ...(!isWindowsPlatform()
      ? [{
          id: "apple" as AIProcessingMode,
          label: "Apple Intelligence",
          logo: "apple-intelligence",
          note: status?.appleIntelligence?.available ? "On-device macOS Foundation Models" : "Unavailable on this Mac",
        }]
      : []),
    { id: "offline", label: "Built-in offline", logo: "builtin", note: "Deterministic local fallback only" },
  ];

  const tip = resolved?.detail ? `${effectiveLabel} — ${resolved.detail}` : effectiveLabel;

  return (
    <span ref={wrapRef} className={"ai-pill-wrap" + (compact ? " compact" : "") + (className ? " " + className : "")}>
      <button
        type="button"
        className="ai-pill"
        data-tip={tip}
        aria-label={readOnly ? `AI engine: ${effectiveLabel}` : `Switch AI engine (${effectiveLabel})`}
        aria-haspopup={readOnly ? undefined : "dialog"}
        aria-expanded={readOnly ? undefined : open}
        onClick={() => {
          if (readOnly) {
            onOpenSettings?.();
          } else {
            setOpen((v) => !v);
          }
        }}
      >
        <span className={"ai-dot " + dotClass} aria-hidden="true" />
        {logoId === "builtin"
          ? <Icons.cpu />
          : <ProviderLogo id={logoId} size={13} />}
        <span className="ai-pill-lbl">{displayLabel}</span>
        {!readOnly && <span className="ai-pill-chev" aria-hidden="true"><Icons.chevDown /></span>}
      </button>

      {open && !readOnly && (
        <div className="ai-pop" role="dialog" aria-label="AI Engine Switcher">
          <div className="ai-pop-head">
            <span className="ai-pop-head-top">
              <span className={"ai-dot " + dotClass} aria-hidden="true" />
              <span>{task === "dictation" ? "Dictation engine" : "Notes & Ask engine"}</span>
            </span>
            <strong>{effectiveLabel}</strong>
            <small>{resolved?.detail ?? "Checking local and connected engines…"}</small>
            {error && <small role="alert" style={{ color: "var(--live-text)" }}>{error}</small>}
          </div>

          <div className="ai-pop-list" role="radiogroup" aria-label="AI Processing Mode">
            {modes.map((m) => {
              const checked = status?.mode === m.id;
              return (
                <button
                  key={m.id}
                  type="button"
                  role="radio"
                  aria-checked={checked}
                  className="ai-pop-opt"
                  disabled={busy}
                  onClick={() => {
                    void switchAI({ mode: m.id });
                  }}
                >
                  {m.logo === "builtin"
                    ? <Icons.cpu />
                    : <ProviderLogo id={m.logo} size={16} />}
                  <span className="ai-pop-opt-w">
                    <b>{m.label}</b>
                    <small>{m.note}</small>
                  </span>
                  {checked && <span className="ai-pop-check" aria-hidden="true"><Icons.check /></span>}
                </button>
              );
            })}
          </div>

          {detectedCLIs.length > 0 && (
            <div className="ai-pop-clis" role="radiogroup" aria-label="Preferred CLI">
              <span>CLI</span>
              {(["auto", ...detectedCLIs.map((c) => c.id as AISubscriptionCLI)] as AISubscriptionCLI[]).map((cid) => {
                const label = cid === "auto"
                  ? "Auto"
                  : cid === "claude"
                    ? "Claude Code"
                    : cid === "codex"
                      ? "Codex"
                      : "Gemini CLI";
                return (
                  <button
                    key={cid}
                    type="button"
                    role="radio"
                    aria-checked={preferredCLI === cid}
                    className="ai-cli-chip"
                    disabled={busy}
                    onClick={() => {
                      void switchAI({ preferredCLI: cid });
                    }}
                  >
                    {label}
                  </button>
                );
              })}
            </div>
          )}

          <div className="ai-pop-foot">
            <button
              type="button"
              className="ai-pop-link"
              onClick={() => {
                setOpen(false);
                onOpenSettings?.();
              }}
            >
              <Icons.gear />
              All AI &amp; Model Settings…
            </button>
          </div>
        </div>
      )}
    </span>
  );
}

export function AIActivityBanner({
  active,
  justFinished = false,
  title,
  engineLabel,
  engineId,
  phases,
  startedAtMs = null,
  fallbackWarning = null,
  onSwitchEngine,
}: {
  active: boolean;
  justFinished?: boolean;
  title: string;
  engineLabel?: string | null;
  engineId?: string | null;
  phases?: { title: string; state: "pending" | "active" | "complete" }[];
  startedAtMs?: number | null;
  fallbackWarning?: string | null;
  onSwitchEngine?: () => void;
}) {
  const [elapsedMs, setElapsedMs] = useState(0);

  useEffect(() => {
    if (!active) {
      setElapsedMs(0);
      return;
    }
    const base = startedAtMs ?? Date.now();
    const tick = () => setElapsedMs(Math.max(0, Date.now() - base));
    tick();
    const id = window.setInterval(tick, 100);
    return () => window.clearInterval(id);
  }, [active, startedAtMs]);

  if (!active && !justFinished && !fallbackWarning) return null;

  const isFallback = engineId === "apple" || engineId === "offline";
  const warningText = fallbackWarning ?? (active && isFallback
    ? `Running on ${engineLabel ?? "built-in fallback"}. Connect Gemini, Claude Code, Codex, or Local AI for stronger notes & Q&A.`
    : null);

  return (
    <div className={"ai-act" + (justFinished && !active ? " done" : "")} role="status" aria-live="polite">
      {(active || justFinished) && (
        <div className="ai-act-top">
          <span className="ai-act-ring" aria-hidden="true">
            {!active && justFinished && <Icons.check />}
          </span>
          <div className="ai-act-meta">
            <b>{title}</b>
            <small>{engineLabel ? `Engine: ${engineLabel}` : "Resolving active AI engine…"}</small>
          </div>
          {active && (
            <span className="ai-act-timer">{(elapsedMs / 1000).toFixed(1)}s</span>
          )}
        </div>
      )}

      {active && phases && phases.length > 0 && (
        <ul className="ai-act-phases">
          {phases.map((p, i) => (
            <li key={i} className={"ai-act-phase " + p.state}>
              {p.state === "complete"
                ? <Icons.check />
                : p.state === "active"
                  ? <span className="ai-dot busy" aria-hidden="true" />
                  : <span className="ai-dot" aria-hidden="true" />}
              <span>{p.title}</span>
            </li>
          ))}
        </ul>
      )}

      {warningText && (
        <div className="ai-act-warn">
          <span>{warningText}</span>
          {onSwitchEngine && (
            <button type="button" className="btn s sm" onClick={onSwitchEngine}>
              Switch AI…
            </button>
          )}
        </div>
      )}
    </div>
  );
}
