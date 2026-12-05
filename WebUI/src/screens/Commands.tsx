import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Dialog } from "@base-ui/react/dialog";
import { Switch } from "@base-ui/react/switch";
import {
  call,
  onPush,
  type AICommandFolderBinding,
  type ClientLaunchResult,
  type CommandPairingPayload,
  type CommandPairingStartResult,
  type CommandReplyMode,
  type CommandTarget,
  type CommandWebhookAuthMode,
  type CommandWebhookDTO,
  type CommandWebhookPayloadFormat,
  type CommandWebhookPreset,
  type CommandWebhookTestResult,
  type FullSettings,
  type SaveCommandWebhookParams,
} from "../bridge";
import { Icons } from "../components/Icons";
import { Keys } from "../components/Keys";
import { BOT_NAMES, BotLogo } from "../components/BrandLogos";
import {
  addBinding,
  COMMAND_REPLY_MODE_OPTIONS,
  folderDisplay,
  inferWebhookPresetFromUrl,
  parseManualSetupSnippet,
  removeBinding,
  resolveCommandTarget,
  updateBinding,
  validateBindings,
  validateWebhookUrl,
  WEBHOOK_PRESETS,
  webhookEndpointOrigin,
} from "../commands";
import { announceSettingsChanged, hotkeyInfo } from "../hotkeys";
import { SettingsHead } from "./Settings";
import "../screens.css";
import "./commands.css";
import { byPlatform } from "../platform";
import { SettingsSection } from "../components/SettingsLayout";

// Settings › Commands: speak a task in Command Mode and Resonant hands it to
// a connected webhook/agent or local AI app.

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

type CommandPatch = {
  aiCommandsEnabled?: boolean;
  aiCommandDefaultBotId?: string;
  aiCommandDefaultFolder?: string;
  aiCommandFolderBindings?: AICommandFolderBinding[];
  aiCommandReplyMode?: CommandReplyMode;
};

const REASON_LABEL = {
  explicit: "chosen target",
  prefix: "spoken prefix",
  "folder-rule": "folder rule",
  default: "default target",
  fallback: "fallback",
} as const;

const AUTH_LABEL: Record<CommandWebhookAuthMode, string> = {
  bearer: "Bearer",
  header: "Header",
  hmac: "HMAC",
  none: "URL token",
};

const STARTER_IDS: CommandWebhookPreset[] = ["grokbot", "openclaw", "custom"];

const PAYLOAD_OPTIONS: { value: CommandWebhookPayloadFormat; label: string }[] = [
  { value: "text", label: 'JSON {"text": "…"}' },
  { value: "message", label: 'JSON {"message": "…"}' },
  { value: "prompt", label: 'JSON {"prompt": "…"}' },
  { value: "content", label: 'JSON {"content": "…"}' },
  { value: "envelope", label: "Resonant event envelope" },
];

type HeaderPair = { key: string; value: string; saved?: boolean };

type WebhookDraft = {
  id?: string;
  preset: CommandWebhookPreset;
  name: string;
  url: string;
  authMode: CommandWebhookAuthMode;
  authHeaderName: string;
  signaturePrefix: string;
  payloadFormat: CommandWebhookPayloadFormat;
  triggerPrefix: string;
  includeContext: boolean;
  extraHeaders: HeaderPair[];
  enabled: boolean;
  secret: string;
  clearSecret: boolean;
  setAsDefault: boolean;
  pairingSessionId?: string;
};

function makeDraftFromPreset(presetId: CommandWebhookPreset, setAsDefault: boolean): WebhookDraft {
  const info = WEBHOOK_PRESETS.find((p) => p.id === presetId) ?? WEBHOOK_PRESETS[0];
  return {
    preset: info.id,
    name: info.defaultName,
    url: "",
    authMode: info.defaultAuthMode,
    authHeaderName: info.defaultAuthHeaderName ?? "",
    signaturePrefix: info.defaultSignaturePrefix ?? "sha256=",
    payloadFormat: info.defaultPayloadFormat,
    triggerPrefix: "",
    includeContext: false,
    extraHeaders: [],
    enabled: true,
    secret: "",
    clearSecret: false,
    setAsDefault,
  };
}

function makeDraftFromWebhook(w: CommandWebhookDTO, isDefault: boolean): WebhookDraft {
  const extraHeaders: HeaderPair[] = (w.extraHeaderNames ?? []).map((key) => ({ key, value: "", saved: true }));
  return {
    id: w.id,
    preset: w.preset,
    name: w.name,
    url: w.url,
    authMode: w.authMode,
    authHeaderName: w.authHeaderName ?? "",
    signaturePrefix: w.signaturePrefix ?? "sha256=",
    payloadFormat: w.payloadFormat,
    triggerPrefix: w.triggerPrefix ?? "",
    includeContext: w.includeContext,
    extraHeaders,
    enabled: w.enabled,
    secret: "",
    clearSecret: false,
    setAsDefault: isDefault,
  };
}

function draftToSaveParams(d: WebhookDraft, originChanged: boolean): SaveCommandWebhookParams {
  const extraHeaders: Record<string, string> = {};
  const keepExtraHeaderNames: string[] = [];
  for (const row of d.extraHeaders) {
    const k = row.key.trim();
    const v = row.value.trim();
    if (!k) continue;
    if (v) {
      extraHeaders[k] = v;
    } else if (row.saved && !originChanged) {
      keepExtraHeaderNames.push(k);
    }
  }
  return {
    ...(d.id ? { id: d.id } : {}),
    name: d.name.trim(),
    preset: d.preset,
    url: d.url.trim(),
    authMode: d.authMode,
    ...(d.authHeaderName.trim() ? { authHeaderName: d.authHeaderName.trim() } : {}),
    ...(d.authMode === "hmac" ? { signaturePrefix: d.signaturePrefix } : {}),
    payloadFormat: d.payloadFormat,
    ...(d.triggerPrefix.trim() ? { triggerPrefix: d.triggerPrefix.trim() } : {}),
    includeContext: d.includeContext,
    extraHeaders,
    keepExtraHeaderNames,
    enabled: d.enabled,
    ...(d.secret.trim() ? { secret: d.secret.trim() } : {}),
    ...(d.clearSecret ? { clearSecret: true } : {}),
    setAsDefault: d.setAsDefault,
    ...(d.pairingSessionId ? { pairingSessionId: d.pairingSessionId } : {}),
  };
}

const nameOf = (id: string, targets: CommandTarget[]) => targets.find((t) => t.id === id)?.name ?? BOT_NAMES[id] ?? id;

function BotSelect({ value, targets, onChange, label, auto }: {
  value: string;
  targets: CommandTarget[];
  onChange: (v: string) => void;
  label: string;
  /** Adds a first "auto" option with this text (value ""). */
  auto?: string;
}) {
  const selected = targets.find((t) => t.id === value);
  const webhookTargets = targets.filter((t) => t.kind === "webhook");
  const localTargets = targets.filter((t) => t.kind !== "webhook");
  return (
    <span className="cmd-bot-select">
      {value && (
        <span className="cmd-bot-select-logo">
          <BotLogo id={value} name={nameOf(value, targets)} preset={selected?.preset} size={16} />
        </span>
      )}
      <span className="set-select-wrap">
        <select className={"set-select" + (value ? " with-logo" : "")} aria-label={label} value={value} onChange={(e) => onChange(e.target.value)}>
          {auto !== undefined && <option value="">{auto}</option>}
          {value && !selected && <option value={value}>{nameOf(value, targets)}</option>}
          {webhookTargets.length > 0 ? (
            <>
              <optgroup label="Webhooks">
                {webhookTargets.map((t) => (
                  <option key={t.id} value={t.id}>{t.name}{t.enabled === false ? " (paused)" : ""}</option>
                ))}
              </optgroup>
              <optgroup label="Local apps">
                {localTargets.map((t) => (
                  <option key={t.id} value={t.id}>{t.name}{t.installed ? "" : " (not installed)"}</option>
                ))}
              </optgroup>
            </>
          ) : (
            localTargets.map((t) => (
              <option key={t.id} value={t.id}>{t.name}{t.installed ? "" : " (not installed)"}</option>
            ))
          )}
        </select>
        <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
      </span>
    </span>
  );
}

export function CommandsScreen({ onBack }: { onBack?: () => void }) {
  const [s, setS] = useState<FullSettings | null>(null);
  const [targets, setTargets] = useState<CommandTarget[]>([]);
  const [webhooks, setWebhooks] = useState<CommandWebhookDTO[]>([]);
  const [error, setError] = useState<string | null>(null);

  const [editorOpen, setEditorOpen] = useState(false);
  const [draft, setDraft] = useState<WebhookDraft | null>(null);
  const [modalError, setModalError] = useState<string | null>(null);
  const [showSecret, setShowSecret] = useState(false);
  const [savingWebhook, setSavingWebhook] = useState(false);
  const [verifyingConnect, setVerifyingConnect] = useState(false);
  const [testingDraft, setTestingDraft] = useState(false);
  const [draftTestResult, setDraftTestResult] = useState<CommandWebhookTestResult | null>(null);
  const [connectedSummary, setConnectedSummary] = useState<{
    name: string;
    preset: CommandWebhookPreset;
    host: string | null;
    statusCode: number | null;
    latencyMs: number;
    webhookId: string;
  } | null>(null);
  const [connectedRetest, setConnectedRetest] = useState<CommandWebhookTestResult | null>(null);
  const [testingCardId, setTestingCardId] = useState<string | null>(null);
  const [cardTests, setCardTests] = useState<Record<string, CommandWebhookTestResult>>({});

  const [newRuleFolder, setNewRuleFolder] = useState<string | null>(null);
  const [newRuleBot, setNewRuleBot] = useState("");
  const [prompt, setPrompt] = useState("");
  const [testBot, setTestBot] = useState("");
  const [running, setRunning] = useState(false);
  const [result, setResult] = useState<{ ok: boolean; text: string; replyText?: string; steps?: string[] } | null>(null);
  const [pairingStart, setPairingStart] = useState<CommandPairingStartResult | null>(null);
  const [pairingStarting, setPairingStarting] = useState(false);
  const [pendingPairing, setPendingPairing] = useState<CommandPairingPayload | null>(null);
  const [pairingError, setPairingError] = useState<string | null>(null);
  const [manualExpanded, setManualExpanded] = useState(false);
  const [snippetText, setSnippetText] = useState("");
  const [snippetError, setSnippetError] = useState<string | null>(null);
  const [pairNote, setPairNote] = useState<string | null>(null);
  const seq = useRef(0);
  const modalRef = useRef<HTMLDivElement>(null);
  const keyInputRef = useRef<HTMLInputElement>(null);
  const webhooksRef = useRef<CommandWebhookDTO[]>([]);

  const load = useCallback(() => {
    call("settings.full").then((r) => { setS(r); setError(null); }).catch((e) => setError(errorText(e)));
    call("commands.targets").then(setTargets).catch(() => undefined);
    call("commands.webhooks.list")
      .then((list) => {
        webhooksRef.current = list;
        setWebhooks(list);
      })
      .catch(() => undefined);
  }, []);
  useEffect(() => { load(); }, [load]);
  useEffect(() => { webhooksRef.current = webhooks; }, [webhooks]);

  const applyPairingPayload = useCallback((payload: CommandPairingPayload) => {
    const existingByUrl = webhooksRef.current.find((w) => w.url.trim() === payload.url.trim()) ?? null;
    setPendingPairing(payload);
    setPairingStart(null);
    setPairingError(null);
    setPairNote(null);
    setModalError(null);
    setDraftTestResult(null);
    setConnectedSummary(null);
    setConnectedRetest(null);
    setShowSecret(false);
    setManualExpanded(false);
    setDraft({
      ...(existingByUrl ? { id: existingByUrl.id } : {}),
      preset: payload.preset,
      name: existingByUrl?.name ?? payload.name,
      url: payload.url,
      authMode: payload.authMode,
      authHeaderName: payload.authHeaderName ?? "",
      signaturePrefix: payload.signaturePrefix ?? "sha256=",
      payloadFormat: payload.payloadFormat,
      triggerPrefix: payload.triggerPrefix ?? existingByUrl?.triggerPrefix ?? "",
      includeContext: Boolean(payload.includeContext),
      extraHeaders: existingByUrl
        ? (existingByUrl.extraHeaderNames ?? []).map((key) => ({ key, value: "", saved: true }))
        : [],
      enabled: true,
      secret: "",
      clearSecret: false,
      setAsDefault: true,
      pairingSessionId: payload.sessionId,
    });
    setEditorOpen(true);
  }, []);

  useEffect(() => {
    if (!pendingPairing || !draft || draft.id || webhooks.length === 0) return;
    const match = webhooks.find((w) => w.url.trim() === draft.url.trim());
    if (!match || match.url.trim() !== pendingPairing.url.trim()) return;
    setDraft((prev) => (prev && !prev.id
      ? {
          ...prev,
          id: match.id,
          name: match.name || prev.name,
          triggerPrefix: prev.triggerPrefix || match.triggerPrefix || "",
          extraHeaders: (match.extraHeaderNames ?? []).map((key) => ({ key, value: "", saved: true })),
        }
      : prev));
  }, [webhooks, pendingPairing, draft]);

  const checkPendingPairing = useCallback(() => {
    call("commands.pairing.pending")
      .then((res) => {
        if (res.pending) {
          applyPairingPayload(res.pending);
        } else if (res.error) {
          setPairingError(res.error);
        }
      })
      .catch(() => undefined);
  }, [applyPairingPayload]);

  useEffect(() => {
    checkPendingPairing();
    return onPush((e) => {
      if (e.name === "commands.pairing" && e.payload) {
        applyPairingPayload(e.payload);
      } else if (e.name === "nav.open") {
        checkPendingPairing();
      }
    });
  }, [applyPairingPayload, checkPendingPairing]);

  useEffect(() => {
    if (
      editorOpen
      && pendingPairing
      && !connectedSummary
      && !pendingPairing.hasSecret
      && draft?.authMode !== "none"
    ) {
      const id = setTimeout(() => {
        keyInputRef.current?.focus();
      }, 20);
      return () => clearTimeout(id);
    }
  }, [editorOpen, pendingPairing, connectedSummary, draft?.authMode]);

  const update = useCallback(async (patch: CommandPatch) => {
    const n = ++seq.current;
    setError(null);
    setS((prev) => (prev ? { ...prev, ...patch } : prev));
    try {
      const next = await call("settings.update", { patch });
      if (n === seq.current) setS(next);
      announceSettingsChanged();
    } catch (e) {
      if (n === seq.current) { setError(errorText(e)); load(); }
    }
  }, [load]);

  const hk = hotkeyInfo(s);
  const enabled = s?.aiCommandsEnabled !== false;
  const defaultBot = s?.aiCommandDefaultBotId ?? "";
  const defaultFolder = s?.aiCommandDefaultFolder ?? "";
  const bindings = useMemo(() => validateBindings(s?.aiCommandFolderBindings), [s?.aiCommandFolderBindings]);

  const orderedTargets = useMemo(() => {
    const wh = targets.filter((t) => t.kind === "webhook");
    const local = [...targets.filter((t) => t.kind !== "webhook")].sort(
      (a, b) => Number(b.installed) - Number(a.installed),
    );
    return [...wh, ...local];
  }, [targets]);

  const starters = useMemo(
    () => STARTER_IDS.map((id) => WEBHOOK_PRESETS.find((p) => p.id === id)).filter((p): p is NonNullable<typeof p> => Boolean(p)),
    [],
  );

  const openNewWebhook = (preset: CommandWebhookPreset = "grokbot") => {
    setDraft(makeDraftFromPreset(preset, webhooks.length === 0));
    setDraftTestResult(null);
    setConnectedSummary(null);
    setConnectedRetest(null);
    setModalError(null);
    setShowSecret(false);
    setPendingPairing(null);
    setPairingError(null);
    setManualExpanded(false);
    setSnippetText("");
    setSnippetError(null);
    setPairNote(null);
    setEditorOpen(true);
  };

  const openStarterConnect = (preset: CommandWebhookPreset) => {
    openNewWebhook(preset);
    if (preset === "grokbot" || preset === "openclaw") {
      void startGuidedPairing(preset, "deeplink");
    }
  };

  const openEditWebhook = (w: CommandWebhookDTO) => {
    setDraft(makeDraftFromWebhook(w, defaultBot === w.id));
    setDraftTestResult(null);
    setConnectedSummary(null);
    setConnectedRetest(null);
    setModalError(null);
    setShowSecret(false);
    setPendingPairing(null);
    setManualExpanded(true);
    setPairNote(null);
    setEditorOpen(true);
  };

  const closeEditor = () => {
    setEditorOpen(false);
    setDraft(null);
    setDraftTestResult(null);
    setConnectedSummary(null);
    setConnectedRetest(null);
    setModalError(null);
    setShowSecret(false);
  };

  const startGuidedPairing = async (preset: CommandWebhookPreset, mode: "deeplink" | "copy") => {
    if (pairingStarting) return;
    setPairingStarting(true);
    setModalError(null);
    setPairingError(null);
    try {
      const launchApp = mode === "deeplink";
      const res = await call("commands.pairing.start", { preset, launchApp });
      setPairingStart(res);
      const label = WEBHOOK_PRESETS.find((p) => p.id === preset)?.label ?? "agent";
      if (res.launchMessage) {
        setPairNote(res.launchMessage);
      } else if (launchApp && res.launchedApp) {
        setPairNote(`Opened ${label} and copied instructions. Finish in ${label} to return here.`);
      } else if (launchApp) {
        setPairNote(`Setup instructions copied — paste them into ${label} and send its reply link or webhook URL back here.`);
      } else {
        setPairNote(`Instructions copied to clipboard. Paste them into ${label} — waiting for setup.`);
      }
    } catch (e) {
      setModalError(errorText(e));
    } finally {
      setPairingStarting(false);
    }
  };

  const cancelGuidedPairing = async () => {
    const sid = pairingStart?.sessionId ?? pendingPairing?.sessionId;
    setPairingStart(null);
    setPendingPairing(null);
    setPairNote(null);
    await call("commands.pairing.cancel", sid ? { sessionId: sid } : {}).catch(() => undefined);
  };

  const applyPastedSnippet = (raw: string) => {
    setSnippetText(raw);
    if (!raw.trim()) {
      setSnippetError(null);
      return;
    }
    const parsed = parseManualSetupSnippet(raw);
    if (!parsed) {
      setSnippetError("Paste a valid https:// webhook URL, connect link, curl command, or JSON block.");
      return;
    }
    setSnippetError(null);
    setDraft((prev) => {
      if (!prev) return prev;
      return {
        ...prev,
        url: parsed.url,
        ...(parsed.name ? { name: parsed.name } : {}),
        ...(parsed.preset ? { preset: parsed.preset } : {}),
        ...(parsed.authMode ? { authMode: parsed.authMode } : {}),
        ...(parsed.authHeaderName ? { authHeaderName: parsed.authHeaderName } : {}),
        ...(parsed.signaturePrefix !== undefined ? { signaturePrefix: parsed.signaturePrefix } : {}),
        ...(parsed.payloadFormat ? { payloadFormat: parsed.payloadFormat } : {}),
        ...(parsed.triggerPrefix ? { triggerPrefix: parsed.triggerPrefix } : {}),
        ...(parsed.includeContext !== undefined ? { includeContext: parsed.includeContext } : {}),
        ...(parsed.secret ? { secret: parsed.secret, clearSecret: false } : {}),
      };
    });
  };

  const switchPreset = (presetId: CommandWebhookPreset) => {
    setDraft((prev) => {
      if (!prev) return prev;
      const oldInfo = WEBHOOK_PRESETS.find((p) => p.id === prev.preset);
      const nextInfo = WEBHOOK_PRESETS.find((p) => p.id === presetId) ?? WEBHOOK_PRESETS[0];
      const keepCustomName = prev.id || (prev.name.trim() && oldInfo && prev.name.trim() !== oldInfo.defaultName);
      return {
        ...prev,
        preset: presetId,
        name: keepCustomName ? prev.name : nextInfo.defaultName,
        authMode: prev.id ? prev.authMode : nextInfo.defaultAuthMode,
        payloadFormat: prev.id ? prev.payloadFormat : nextInfo.defaultPayloadFormat,
        authHeaderName: prev.id ? prev.authHeaderName : (nextInfo.defaultAuthHeaderName ?? ""),
        signaturePrefix: prev.id ? prev.signaturePrefix : (nextInfo.defaultSignaturePrefix ?? "sha256="),
      };
    });
    setDraftTestResult(null);
    setModalError(null);
  };

  const editingExisting = draft?.id ? webhooks.find((w) => w.id === draft.id) ?? null : null;
  const draftUrlCheck = useMemo(() => (draft ? validateWebhookUrl(draft.url) : null), [draft]);
  const originChanged = useMemo(() => {
    if (!draft || !editingExisting) return false;
    const nextOrigin = webhookEndpointOrigin(draft.url);
    const prevOrigin = webhookEndpointOrigin(editingExisting.url);
    return Boolean(nextOrigin && prevOrigin && nextOrigin !== prevOrigin);
  }, [draft, editingExisting]);
  const needsNewSecretForEndpoint = Boolean(
    draft && originChanged && draft.authMode !== "none" && !draft.secret.trim(),
  );

  const verifyAndConnect = async (overrideSecret?: string) => {
    if (!draft || verifyingConnect || savingWebhook) return;
    const effectiveDraft: WebhookDraft = overrideSecret !== undefined
      ? { ...draft, secret: overrideSecret, clearSecret: false }
      : draft;
    if (!effectiveDraft.name.trim()) {
      setModalError("Enter a webhook name.");
      return;
    }
    const urlCheck = validateWebhookUrl(effectiveDraft.url);
    if (!urlCheck.ok) {
      setModalError(urlCheck.error ?? "Invalid webhook URL.");
      return;
    }
    const effOriginChanged = Boolean(
      editingExisting
      && webhookEndpointOrigin(effectiveDraft.url)
      && webhookEndpointOrigin(editingExisting.url)
      && webhookEndpointOrigin(effectiveDraft.url) !== webhookEndpointOrigin(editingExisting.url),
    );
    if (effOriginChanged && effectiveDraft.authMode !== "none" && !effectiveDraft.secret.trim()) {
      setModalError("Endpoint changed. Enter a new webhook key before verifying.");
      return;
    }
    const hasKey =
      effectiveDraft.authMode === "none"
      || Boolean(effectiveDraft.secret.trim())
      || Boolean(pendingPairing?.hasSecret)
      || Boolean(editingExisting?.hasSecret && !effOriginChanged && !effectiveDraft.clearSecret);
    if (!hasKey) {
      setModalError("Paste your webhook key first.");
      keyInputRef.current?.focus();
      return;
    }

    setVerifyingConnect(true);
    setModalError(null);
    setDraftTestResult(null);
    try {
      const saveParams = draftToSaveParams(effectiveDraft, effOriginChanged);
      const testRes = await call("commands.webhooks.test", { draft: saveParams });
      setDraftTestResult(testRes);
      if (!testRes.ok) {
        keyInputRef.current?.focus();
        keyInputRef.current?.select();
        return;
      }

      const existingIds = new Set(webhooks.map((w) => w.id));
      const nextList = await call("commands.webhooks.save", saveParams);
      webhooksRef.current = nextList;
      setWebhooks(nextList);
      setPendingPairing(null);
      setPairingStart(null);
      setPairNote(null);
      setPairingError(null);
      const [nextSettings, nextTargets] = await Promise.all([
        call("settings.full"),
        call("commands.targets"),
      ]);
      setS(nextSettings);
      setTargets(nextTargets);
      announceSettingsChanged();

      const saved = (saveParams.id ? nextList.find((w) => w.id === saveParams.id) : undefined)
        ?? nextList.find((w) => !existingIds.has(w.id))
        ?? nextList.find((w) => w.url.trim() === saveParams.url);
      setConnectedRetest(null);
      setConnectedSummary({
        name: saved?.name ?? effectiveDraft.name.trim(),
        preset: saved?.preset ?? effectiveDraft.preset,
        host: saved?.host ?? urlCheck.host ?? null,
        statusCode: testRes.statusCode ?? 200,
        latencyMs: testRes.latencyMs,
        webhookId: saved?.id ?? "",
      });
    } catch (e) {
      setModalError(errorText(e));
    } finally {
      setVerifyingConnect(false);
    }
  };

  const pasteKeyAndConnect = async () => {
    if (!draft || verifyingConnect || savingWebhook) return;
    setModalError(null);
    setDraftTestResult(null);
    try {
      const res = await call("clipboard.read");
      const raw = res?.text ?? "";
      const trimmed = raw.trim();
      const cleaned = draft.authMode === "bearer"
        ? trimmed.replace(/^bearer\s+/i, "").trim()
        : trimmed;
      const looksInvalid =
        !cleaned
        || /[\r\n]/.test(cleaned)
        || /^(?:https?|resonant(?:mac)?(?:-dev)?):\/\//i.test(cleaned)
        || (draft.authMode === "bearer" && /\s/.test(cleaned));
      if (looksInvalid) {
        setModalError("Copy the Webhook key from your agent first, then click Paste key & Connect (or paste it above).");
        keyInputRef.current?.focus();
        return;
      }
      setDraft((prev) => (prev ? { ...prev, secret: cleaned, clearSecret: false } : prev));
      await verifyAndConnect(cleaned);
    } catch (e) {
      setModalError(errorText(e));
    }
  };

  const retestConnectedWebhook = async () => {
    if (!connectedSummary?.webhookId || testingDraft) return;
    setTestingDraft(true);
    try {
      const res = await call("commands.webhooks.test", { id: connectedSummary.webhookId });
      setConnectedRetest(res);
    } catch (e) {
      setConnectedRetest({ ok: false, statusCode: null, latencyMs: 0, message: errorText(e), responsePreview: null });
    } finally {
      setTestingDraft(false);
    }
  };

  const saveWebhook = async (andTest = false) => {
    if (!draft || savingWebhook) return;
    if (!draft.name.trim()) {
      setModalError("Enter a webhook name.");
      return;
    }
    const urlCheck = validateWebhookUrl(draft.url);
    if (!urlCheck.ok) {
      setModalError(urlCheck.error ?? "Invalid webhook URL.");
      return;
    }
    if (needsNewSecretForEndpoint) {
      setModalError("Endpoint changed. Enter a new webhook key before saving.");
      return;
    }
    const existingIds = new Set(webhooks.map((w) => w.id));
    setSavingWebhook(true);
    setModalError(null);
    try {
      const nextList = await call("commands.webhooks.save", draftToSaveParams(draft, originChanged));
      setWebhooks(nextList);
      setPendingPairing(null);
      setPairingStart(null);
      setPairNote(null);
      closeEditor();
      const [nextSettings, nextTargets] = await Promise.all([
        call("settings.full"),
        call("commands.targets"),
      ]);
      setS(nextSettings);
      setTargets(nextTargets);
      announceSettingsChanged();
      if (andTest) {
        const saved = nextList.find((w) => !existingIds.has(w.id))
          ?? nextList.find((w) => w.url.trim() === draft.url.trim());
        if (saved) {
          void testSavedWebhook(saved);
        }
      }
    } catch (e) {
      setModalError(errorText(e));
    } finally {
      setSavingWebhook(false);
    }
  };

  const deleteWebhook = async (w: CommandWebhookDTO) => {
    setError(null);
    try {
      const nextList = await call("commands.webhooks.delete", { id: w.id });
      setWebhooks(nextList);
      if (draft?.id === w.id) closeEditor();
      const [nextSettings, nextTargets] = await Promise.all([
        call("settings.full"),
        call("commands.targets"),
      ]);
      setS(nextSettings);
      setTargets(nextTargets);
      announceSettingsChanged();
    } catch (e) {
      setError(errorText(e));
    }
  };

  const testDraftWebhook = async () => {
    if (!draft || testingDraft) return;
    const urlCheck = validateWebhookUrl(draft.url);
    if (!urlCheck.ok) {
      setDraftTestResult({ ok: false, statusCode: null, latencyMs: 0, message: urlCheck.error ?? "Invalid URL.", responsePreview: null });
      return;
    }
    if (needsNewSecretForEndpoint) {
      setDraftTestResult({ ok: false, statusCode: null, latencyMs: 0, message: "Endpoint changed. Enter a new webhook key before testing.", responsePreview: null });
      return;
    }
    setTestingDraft(true);
    setDraftTestResult(null);
    setModalError(null);
    try {
      const res = await call("commands.webhooks.test", { draft: draftToSaveParams(draft, originChanged) });
      setDraftTestResult(res);
    } catch (e) {
      setDraftTestResult({ ok: false, statusCode: null, latencyMs: 0, message: errorText(e), responsePreview: null });
    } finally {
      setTestingDraft(false);
    }
  };

  const testSavedWebhook = async (w: CommandWebhookDTO) => {
    if (testingCardId) return;
    setTestingCardId(w.id);
    try {
      const res = await call("commands.webhooks.test", { id: w.id });
      setCardTests((prev) => ({ ...prev, [w.id]: res }));
    } catch (e) {
      setCardTests((prev) => ({
        ...prev,
        [w.id]: { ok: false, statusCode: null, latencyMs: 0, message: errorText(e), responsePreview: null },
      }));
    } finally {
      setTestingCardId(null);
    }
  };

  const pick = async (): Promise<string | null> => {
    try {
      const r = await call("commands.pickFolder");
      return r.path?.trim() || null;
    } catch (e) {
      setError(errorText(e));
      return null;
    }
  };

  const route = resolveCommandTarget({
    folder: defaultFolder,
    bindings,
    defaultBotId: defaultBot,
    explicitBotId: testBot,
    prompt,
    webhooks,
  });
  const routeTarget = targets.find((t) => t.id === route.botId);

  const run = async () => {
    const text = prompt.trim();
    if (!text || running) return;
    setRunning(true);
    setResult(null);
    try {
      const r: ClientLaunchResult = await call("commands.run", {
        prompt: text,
        ...(testBot ? { botId: testBot } : {}),
        ...(defaultFolder ? { folderPath: defaultFolder } : {}),
      });
      setResult({
        ok: r.opened,
        text: r.message || (r.opened ? `Sent to ${r.clientName}${r.copiedToClipboard ? " — prompt copied, paste it in." : "."}` : `Couldn’t send to ${r.clientName}.`),
        replyText: r.replyText ?? undefined,
        steps: r.steps ?? undefined,
      });
    } catch (e) {
      setResult({ ok: false, text: errorText(e) });
    } finally {
      setRunning(false);
    }
  };

  const activePresetInfo = draft
    ? (WEBHOOK_PRESETS.find((p) => p.id === draft.preset) ?? WEBHOOK_PRESETS[0])
    : null;

  const moreSummaryHint = bindings.length > 0
    ? `${bindings.length} rule${bindings.length === 1 ? "" : "s"}`
    : defaultFolder
      ? "Folder set"
      : null;

  return (
    <section className="col set-page cmd-page">
      <SettingsHead
        title="Commands"
        count="Experimental"
        sub="Trigger voice commands with your shortcut and route them to a connected webhook or local app."
        onBack={onBack}
      />

      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={load}>Retry</button>
        </div>
      )}

      <div className="set-body">
        <SettingsSection title="Command mode" description="Hold your shortcut, speak, and Resonant routes it to your agent.">
          <div className="set">
            <div className="cmd-set-lead">
              <b>Command Mode</b>
              <div className={"cmd-keys-inline" + (enabled ? "" : " off")}>
                <Keys verb={hk.verb} keys={hk.commandKeys} size="inline" />
              </div>
            </div>
            <Switch.Root
              className="sw"
              checked={enabled}
              disabled={!s}
              onCheckedChange={(v) => void update({ aiCommandsEnabled: v })}
              aria-label="Command Mode"
            >
              <Switch.Thumb className="sw-th" />
            </Switch.Root>
          </div>

          <div className="set">
            <div>
              <b>Default target</b>
              <small>Used when no spoken prefix or folder rule matches.</small>
            </div>
            <BotSelect
              value={defaultBot}
              targets={orderedTargets}
              onChange={(v) => void update({ aiCommandDefaultBotId: v })}
              label="Default command target"
            />
          </div>

          <div className="set">
            <div>
              <b>When a reply arrives</b>
              <small>Adaptive shows short replies in the floating pill and opens longer replies with one click.</small>
            </div>
            <span className="set-select-wrap">
              <select
                className="set-select"
                aria-label="When a reply arrives"
                value={s?.aiCommandReplyMode ?? "adaptive"}
                disabled={!s}
                onChange={(e) => void update({ aiCommandReplyMode: e.target.value as CommandReplyMode })}
              >
                {COMMAND_REPLY_MODE_OPTIONS.map((opt) => (
                  <option key={opt.value} value={opt.value}>{opt.label}</option>
                ))}
              </select>
              <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
            </span>
          </div>
        </SettingsSection>

        <SettingsSection title="Webhooks" action={<><button type="button" className="btn s sm" onClick={() => openNewWebhook("grokbot")}>
              <Icons.plus />Add
            </button></>}>

          {pairingError && (
            <div className="scr-err cmd-pair-err" role="alert">
              <span>{pairingError}</span>
              <button type="button" className="btn g sm" onClick={() => setPairingError(null)}>Dismiss</button>
            </div>
          )}

          {!editorOpen && (pairingStart || pendingPairing) && (
            <div className="cmd-pair-banner" role="status">
              <div className="cmd-pair-banner-text">
                <span className="cmd-pair-dot" aria-hidden="true" />
                <span>
                  {pendingPairing
                    ? `Connection received from ${pendingPairing.host ?? pendingPairing.name} — ready to confirm.`
                    : `Waiting for ${WEBHOOK_PRESETS.find((p) => p.id === pairingStart?.preset)?.label ?? "agent"} to finish pairing…`}
                </span>
              </div>
              <div className="wr-link-acts">
                <button
                  type="button"
                  className="btn s sm"
                  onClick={() => {
                    if (pendingPairing) {
                      applyPairingPayload(pendingPairing);
                    } else if (pairingStart) {
                      openNewWebhook(pairingStart.preset);
                    }
                  }}
                >
                  {pendingPairing ? "Review" : "Reopen"}
                </button>
                <button type="button" className="btn g sm" onClick={() => void cancelGuidedPairing()}>
                  Cancel
                </button>
              </div>
            </div>
          )}

          {webhooks.length === 0 ? (
            <ul className="cmd-list" aria-label="Connect a webhook">
              {starters.map((p) => (
                <li key={p.id} className="cmd-row">
                  <button
                    type="button"
                    className="cmd-starter"
                    onClick={() => openStarterConnect(p.id)}
                  >
                    <span className="cmd-bot-logo">
                      <BotLogo id={p.id} name={p.label} preset={p.id} size={24} />
                    </span>
                    <span className="cmd-row-info">
                      <b>{p.label}</b>
                      <small>{p.tagline}</small>
                    </span>
                    <span className="btn g sm cmd-starter-cta" aria-hidden="true">Connect</span>
                  </button>
                </li>
              ))}
            </ul>
          ) : (
            <ul className="cmd-list" role="radiogroup" aria-label="Connected webhooks">
              {webhooks.map((w) => {
                const isDefault = defaultBot === w.id;
                const cardTest = cardTests[w.id];
                const isTesting = testingCardId === w.id;
                return (
                  <li key={w.id} className={"cmd-row" + (!w.enabled ? " disabled" : "")}>
                    <div className="cmd-row-main">
                      <button
                        type="button"
                        role="radio"
                        aria-checked={isDefault}
                        className="cmd-row-select"
                        onClick={() => void update({ aiCommandDefaultBotId: w.id })}
                      >
                        <span className="cmd-bot-logo">
                          <BotLogo id={w.id} name={w.name} preset={w.preset} size={24} />
                        </span>
                        <span className="cmd-row-info">
                          <span className="cmd-row-title">
                            <b>{w.name}</b>
                            {isDefault && <span className="set-badge on"><span className="set-dot" />Default</span>}
                            {!w.enabled && <span className="set-badge">Paused</span>}
                            {w.triggerPrefix && <span className="cmd-wh-pill">“{w.triggerPrefix}, …”</span>}
                          </span>
                          <small className="cmd-row-sub">
                            {w.host || "Invalid URL"} · {AUTH_LABEL[w.authMode]} · {w.hasSecret ? "Key saved" : (w.authMode === "none" ? "URL token" : "Key missing")}
                          </small>
                        </span>
                      </button>
                      <div className="cmd-row-acts">
                        <button
                          type="button"
                          className="btn g sm"
                          disabled={Boolean(testingCardId)}
                          onClick={() => void testSavedWebhook(w)}
                        >
                          {isTesting ? "Testing…" : "Test"}
                        </button>
                        <button
                          type="button"
                          className="btn g sm"
                          onClick={() => openEditWebhook(w)}
                        >
                          Edit
                        </button>
                        <button
                          type="button"
                          className="btn g sm icon cmd-rm"
                          aria-label={`Delete ${w.name}`}
                          onClick={() => void deleteWebhook(w)}
                        >
                          <Icons.trash />
                        </button>
                      </div>
                    </div>
                    {cardTest && (
                      <div className={"cmd-wh-status " + (cardTest.ok ? "ok" : "err")} role="status">
                        <span>{cardTest.ok ? "✓ " : ""}{cardTest.message} ({cardTest.latencyMs} ms)</span>
                        {cardTest.responsePreview && <span className="cmd-wh-preview">{cardTest.responsePreview}</span>}
                      </div>
                    )}
                  </li>
                );
              })}
            </ul>
          )}
        </SettingsSection>

        <SettingsSection title="Advanced" description="Workspace folder, folder rules, and a test run." bare>
        <details className="set-card cmd-more">
          <summary className="cmd-more-sum">
            <span>Workspace, folder rules &amp; test</span>
            <span className="cmd-more-right">
              {moreSummaryHint && <span className="cmd-more-hint">{moreSummaryHint}</span>}
              <span className="cmd-more-chev" aria-hidden="true"><Icons.chevDown /></span>
            </span>
          </summary>

          <div className="cmd-more-body">
            <div className="set">
              <div>
                <b>Default folder</b>
                <small>{defaultFolder ? folderDisplay(defaultFolder).short : "No default folder selected."}</small>
              </div>
              <div className="wr-link-acts">
                <button type="button" className="btn s sm" disabled={!s} onClick={async () => { const p = await pick(); if (p) void update({ aiCommandDefaultFolder: p }); }}>
                  Browse…
                </button>
                {defaultFolder && (
                  <button type="button" className="btn g sm" onClick={() => void update({ aiCommandDefaultFolder: "" })}>Clear</button>
                )}
              </div>
            </div>

            <div className="cmd-sub">
              <span className="eyebrow">Folder rules</span>
              {bindings.length > 0 && (
                <ul className="cmd-rules">
                  {bindings.map((b) => (
                    <li className="cmd-rule" key={b.id}>
                      <button
                        type="button"
                        className="cmd-folder btn-like"
                        aria-label={`Change folder ${folderDisplay(b.folderPath).short}`}
                        onClick={async () => { const p = await pick(); if (p) void update({ aiCommandFolderBindings: updateBinding(bindings, b.id, { folderPath: p }) }); }}
                      >
                        <Icons.folder /><span>{folderDisplay(b.folderPath).short}</span>
                      </button>
                      <span className="cmd-arrow" aria-hidden="true"><Icons.chev /></span>
                      <BotSelect
                        label={`Target for ${folderDisplay(b.folderPath).name}`}
                        value={b.botId}
                        targets={orderedTargets}
                        onChange={(v) => void update({ aiCommandFolderBindings: updateBinding(bindings, b.id, { botId: v }) })}
                      />
                      <button
                        type="button"
                        className="btn g sm icon cmd-rm"
                        aria-label={`Remove rule for ${folderDisplay(b.folderPath).name}`}
                        onClick={() => void update({ aiCommandFolderBindings: removeBinding(bindings, b.id) })}
                      >
                        <Icons.trash />
                      </button>
                    </li>
                  ))}
                </ul>
              )}
              {newRuleFolder ? (
                <div className="cmd-rule new">
                  <span className="cmd-folder"><Icons.folder /><span>{folderDisplay(newRuleFolder).short}</span></span>
                  <span className="cmd-arrow" aria-hidden="true"><Icons.chev /></span>
                  <BotSelect label="Target for new rule" value={newRuleBot} targets={orderedTargets} onChange={setNewRuleBot} auto="Choose a target…" />
                  <span className="cmd-rule-acts">
                    <button
                      type="button"
                      className="btn p sm"
                      disabled={!newRuleBot}
                      onClick={() => {
                        void update({ aiCommandFolderBindings: addBinding(bindings, newRuleFolder, newRuleBot) });
                        setNewRuleFolder(null);
                        setNewRuleBot("");
                      }}
                    >
                      Add
                    </button>
                    <button type="button" className="btn g sm" onClick={() => { setNewRuleFolder(null); setNewRuleBot(""); }}>Cancel</button>
                  </span>
                </div>
              ) : (
                <div className="cmd-add">
                  <button
                    type="button"
                    className="btn s sm"
                    disabled={!s}
                    onClick={async () => { const p = await pick(); if (p) { setNewRuleFolder(p); setNewRuleBot(defaultBot); } }}
                  >
                    <Icons.plus />Add folder rule…
                  </button>
                </div>
              )}
            </div>

            <div className="cmd-sub">
              <span className="eyebrow">Try a command</span>
              <form className="cmd-test" onSubmit={(e) => { e.preventDefault(); void run(); }}>
                <input
                  className="ai-input cmd-test-in"
                  value={prompt}
                  onChange={(e) => setPrompt(e.target.value)}
                  placeholder={webhooks.some((w) => w.triggerPrefix) ? `Try “${webhooks.find((w) => w.triggerPrefix)?.triggerPrefix}, summarize my inbox”` : "Summarize the uncommitted changes in this repo"}
                  aria-label="Command to send"
                />
                <BotSelect label="Send to" value={testBot} targets={orderedTargets} onChange={setTestBot} auto="Auto" />
                <button type="submit" className="btn p sm" disabled={!prompt.trim() || running}>
                  {running ? "Sending…" : "Run"}
                </button>
              </form>
              <div className="cmd-route" role="status">
                {result ? (
                  <span className={result.ok ? "cmd-ok" : "cmd-err"}>{result.ok && <Icons.check />}{result.text}</span>
                ) : (
                  <>
                    Routes to{" "}
                    <span className="cmd-route-bot">
                      <BotLogo id={route.botId} name={nameOf(route.botId, targets)} preset={routeTarget?.preset} size={14} />
                      <span>{nameOf(route.botId, targets)}</span>
                    </span>
                    {" "}({REASON_LABEL[route.reason]})
                    {route.strippedPrompt !== undefined && <> · prompt: “{route.strippedPrompt}”</>}
                  </>
                )}
              </div>
              {result?.replyText && (
                <div className="cmd-test-reply">
                  <div className="cmd-test-reply-h">
                    <span className="eyebrow">Reply</span>
                    <button
                      type="button"
                      className="btn g sm"
                      onClick={() => { void call("clipboard.write", { text: result.replyText! }); }}
                    >
                      <Icons.copy />Copy
                    </button>
                  </div>
                  <p className="cmd-test-reply-body">{result.replyText}</p>
                  {result.steps && result.steps.length > 0 && (
                    <details className="cmd-test-steps">
                      <summary>{result.steps.length} step{result.steps.length === 1 ? "" : "s"}</summary>
                      <ul>
                        {result.steps.map((st, idx) => <li key={idx}>{st}</li>)}
                      </ul>
                    </details>
                  )}
                </div>
              )}
            </div>
          </div>
        </details>
        </SettingsSection>
      </div>

      <Dialog.Root open={editorOpen} onOpenChange={(open) => { if (!open) closeEditor(); }}>
        <Dialog.Portal>
          <Dialog.Backdrop className="scrim" />
          <Dialog.Popup
            className="mcp-dlg cmd-dlg"
            ref={modalRef}
            initialFocus={(type) => {
              if (pendingPairing && !connectedSummary && !pendingPairing.hasSecret && draft?.authMode !== "none") {
                return keyInputRef.current ?? modalRef.current;
              }
              return type === "keyboard" ? true : modalRef.current;
            }}
          >
            <div className="mcp-head">
              <div>
                <Dialog.Title className="h2 sm">
                  {connectedSummary
                    ? `${connectedSummary.name} connected`
                    : pendingPairing
                      ? `${draft?.id ? "Update" : "Connect"} ${draft?.name || "agent"}`
                      : draft?.id
                        ? `Edit ${draft.name || "webhook"}`
                        : "Connect an agent"}
                </Dialog.Title>
                {connectedSummary ? (
                  <Dialog.Description className="mcp-sub">
                    Verified and ready for voice commands.
                  </Dialog.Description>
                ) : pendingPairing ? (
                  <Dialog.Description className="mcp-sub">
                    {pendingPairing.hasSecret
                      ? `Ready to verify ${pendingPairing.host ?? "your agent"} and finish setup.`
                      : draft?.authMode === "none"
                        ? `Verify ${pendingPairing.host ?? "your agent"} to finish setup.`
                        : `Paste the Webhook key from ${draft?.name || "your agent"} to verify & connect.`}
                  </Dialog.Description>
                ) : activePresetInfo && (
                  <Dialog.Description className="mcp-sub">{activePresetInfo.hint}</Dialog.Description>
                )}
              </div>
              <Dialog.Close className="btn g sm icon" aria-label="Close">
                <Icons.x />
              </Dialog.Close>
            </div>

            {connectedSummary ? (
              <div className="cmd-dlg-form">
                <div className="cmd-connected" role="status">
                  <div className="cmd-connected-head">
                    <span className="cmd-connected-badge" aria-hidden="true"><Icons.check /></span>
                    <BotLogo id={connectedSummary.preset} name={connectedSummary.name} preset={connectedSummary.preset} size={22} />
                    <div className="cmd-connected-meta">
                      <b>{connectedSummary.name} connected</b>
                      <small className="mono">
                        HTTP {connectedSummary.statusCode ?? 200} · {connectedSummary.latencyMs} ms
                        {connectedSummary.host ? ` · ${connectedSummary.host}` : ""}
                      </small>
                    </div>
                  </div>
                  <p className="cmd-connected-note">
                    We sent a test message to {connectedSummary.name} — check your chat to confirm it arrived.
                    Hold {hk.commandKeys.join(" + ")} anywhere to dictate a command.
                  </p>
                  {connectedRetest && (
                    <div className={"cmd-wh-status " + (connectedRetest.ok ? "ok" : "err")} role="status">
                      <span>{connectedRetest.ok ? "✓ " : ""}{connectedRetest.message} ({connectedRetest.latencyMs} ms)</span>
                      {connectedRetest.responsePreview && <span className="cmd-wh-preview">{connectedRetest.responsePreview}</span>}
                    </div>
                  )}
                </div>

                <div className="dlg-a cmd-dlg-foot">
                  <button
                    type="button"
                    className="btn s sm"
                    disabled={testingDraft || !connectedSummary.webhookId}
                    onClick={() => void retestConnectedWebhook()}
                  >
                    {testingDraft ? "Sending…" : "Send test again"}
                  </button>
                  <button type="button" className="btn p sm" onClick={closeEditor}>
                    Done
                  </button>
                </div>
              </div>
            ) : draft && (
              <form
                className="cmd-dlg-form"
                onSubmit={(e) => {
                  e.preventDefault();
                  if (pendingPairing) {
                    const needsKeyFromClipboard =
                      !pendingPairing.hasSecret
                      && draft.authMode !== "none"
                      && !draft.secret.trim()
                      && !(editingExisting?.hasSecret && !originChanged && !draft.clearSecret);
                    if (needsKeyFromClipboard) {
                      void pasteKeyAndConnect();
                    } else {
                      void verifyAndConnect();
                    }
                  } else {
                    void saveWebhook(false);
                  }
                }}
              >
                {modalError && (
                  <div className="scr-err cmd-dlg-err" role="alert">
                    <span>{modalError}</span>
                  </div>
                )}

                {!pendingPairing && (
                  <div className="cmd-presets-bar" role="group" aria-label="Webhook preset">
                    {WEBHOOK_PRESETS.map((p) => (
                      <button
                        key={p.id}
                        type="button"
                        className={"cmd-preset-pill" + (draft.preset === p.id ? " on" : "")}
                        onClick={() => switchPreset(p.id)}
                      >
                        {(p.id === "grokbot" || p.id === "openclaw") && (
                          <BotLogo id={p.id} name={p.label} preset={p.id} size={14} />
                        )}
                        <span>{p.label}</span>
                      </button>
                    ))}
                  </div>
                )}

                {pendingPairing && (
                  <div className="cmd-pair-confirm">
                    <div className="cmd-pair-confirm-row">
                      <span className="cmd-pair-confirm-id">
                        <BotLogo id={draft.preset} name={draft.name} preset={draft.preset} size={20} />
                        <span className="cmd-pair-host mono">{pendingPairing.host ?? pendingPairing.url}</span>
                      </span>
                      <span className="cmd-wh-tag">
                        {AUTH_LABEL[draft.authMode]} · {draft.payloadFormat}
                        {pendingPairing.verifiedSession === false ? " · External link" : ""}
                      </span>
                    </div>
                    <div className="cmd-pair-confirm-key">
                      {pendingPairing.hasSecret ? (
                        <span className="cmd-saved-hint">
                          <Icons.check /> Key captured securely ({pendingPairing.secretHint ?? "saved in memory until connected"})
                        </span>
                      ) : draft.authMode === "none" ? (
                        <span className="cmd-saved-hint">No authentication key needed.</span>
                      ) : pendingPairing.verifiedSession === false ? (
                        <span className="cmd-pair-caution">
                          Opened from an external link — verify {pendingPairing.host ?? draft.url} belongs to {draft.name} before pasting your key.
                        </span>
                      ) : (
                        <span className="cmd-field-hint">
                          Copy your Webhook key in {draft.name}, then click Paste key &amp; Connect below (or paste it here).
                        </span>
                      )}
                    </div>
                  </div>
                )}

                {!draft.id && !pendingPairing && (
                  <div className="cmd-pair-guide">
                    <div className="cmd-pair-acts">
                      {(draft.preset === "grokbot" || draft.preset === "openclaw") ? (
                        <>
                          <button
                            type="button"
                            className="btn p sm"
                            disabled={pairingStarting}
                            onClick={() => void startGuidedPairing(draft.preset, "deeplink")}
                          >
                            {pairingStarting
                              ? "Opening…"
                              : pairingStart?.preset === draft.preset
                                ? `Open ${activePresetInfo?.label ?? draft.name} again`
                                : `Open in ${activePresetInfo?.label ?? draft.name}`}
                          </button>
                          <button
                            type="button"
                            className="btn s sm"
                            disabled={pairingStarting}
                            onClick={() => void startGuidedPairing(draft.preset, "copy")}
                          >
                            <Icons.copy />Copy instructions
                          </button>
                        </>
                      ) : (
                        <button
                          type="button"
                          className="btn p sm"
                          disabled={pairingStarting}
                          onClick={() => void startGuidedPairing(draft.preset, "copy")}
                        >
                          <Icons.copy />{pairingStarting ? "Starting…" : "Copy setup instructions"}
                        </button>
                      )}
                    </div>

                    {(pairNote || pairingStart) && (
                      <div className="cmd-pair-wait" role="status">
                        <span className="cmd-pair-dot" aria-hidden="true" />
                        <span className="cmd-pair-wait-txt">
                          {pairNote ?? `Waiting for ${activePresetInfo?.label ?? "agent"} to return setup details…`}
                        </span>
                        <button type="button" className="btn g sm" onClick={() => void cancelGuidedPairing()}>
                          Cancel
                        </button>
                      </div>
                    )}

                    {pairingStart && (
                      <details className="cmd-wh-adv">
                        <summary>View setup instructions</summary>
                        <div className="cmd-wh-adv-body">
                          <pre className="cmd-pair-pre">{pairingStart.instructions}</pre>
                        </div>
                      </details>
                    )}
                  </div>
                )}

                {pendingPairing && (
                  <>
                    {draft.authMode !== "none" && !pendingPairing.hasSecret && (
                      <div className="cmd-field">
                        <div className="cmd-field-label-row">
                          <span>Webhook key</span>
                          {editingExisting?.hasSecret && !draft.clearSecret && !originChanged && (
                            <small className="cmd-saved-hint">
                              Saved in {byPlatform("Keychain", "Windows Credential Store")}: {editingExisting.secretHint}
                            </small>
                          )}
                        </div>
                        <div className="wr-link-acts">
                          <input
                            ref={keyInputRef}
                            className="ai-input mono cmd-secret-in"
                            type={showSecret ? "text" : "password"}
                            value={draft.secret}
                            disabled={draft.clearSecret}
                            onChange={(e) => {
                              setDraft({ ...draft, secret: e.target.value, clearSecret: false });
                              setModalError(null);
                              setDraftTestResult(null);
                            }}
                            placeholder={
                              editingExisting?.hasSecret && !originChanged
                                ? "Leave blank to keep saved key, or paste a new one"
                                : "Paste your webhook key"
                            }
                          />
                          <button type="button" className="btn g sm" onClick={() => setShowSecret((v) => !v)}>
                            {showSecret ? "Hide" : "Show"}
                          </button>
                        </div>
                      </div>
                    )}

                    <details className="cmd-adv">
                      <summary>Customize name, spoken prefix &amp; settings</summary>
                      <div className="cmd-adv-body">
                        <div className="cmd-wh-grid">
                          <label className="cmd-field">
                            <span>Name</span>
                            <input
                              className="ai-input"
                              value={draft.name}
                              onChange={(e) => setDraft({ ...draft, name: e.target.value })}
                              placeholder={activePresetInfo?.defaultName ?? "My Agent"}
                              required
                            />
                          </label>

                          <label className="cmd-field">
                            <span>Spoken prefix (optional)</span>
                            <input
                              className="ai-input"
                              value={draft.triggerPrefix}
                              onChange={(e) => setDraft({ ...draft, triggerPrefix: e.target.value })}
                              placeholder="e.g. grok or fig"
                            />
                          </label>
                        </div>

                        <label className="cmd-field">
                          <span>Webhook URL</span>
                          <input
                            className="ai-input mono"
                            value={draft.url}
                            aria-invalid={draft.url.trim().length > 0 && !draftUrlCheck?.ok ? "true" : undefined}
                            onChange={(e) => { setDraft({ ...draft, url: e.target.value }); setDraftTestResult(null); setModalError(null); }}
                            placeholder={activePresetInfo?.urlPlaceholder ?? "https://..."}
                            required
                          />
                          {draft.url.trim().length > 0 && draftUrlCheck && !draftUrlCheck.ok && (
                            <small className="cmd-field-err">{draftUrlCheck.error}</small>
                          )}
                        </label>

                        {pendingPairing.hasSecret && draft.authMode !== "none" && (
                          <div className="cmd-field">
                            <div className="cmd-field-label-row">
                              <span>Webhook key override (optional)</span>
                            </div>
                            <div className="wr-link-acts">
                              <input
                                className="ai-input mono cmd-secret-in"
                                type={showSecret ? "text" : "password"}
                                value={draft.secret}
                                onChange={(e) => setDraft({ ...draft, secret: e.target.value, clearSecret: false })}
                                placeholder="Leave blank to keep captured key"
                              />
                              <button type="button" className="btn g sm" onClick={() => setShowSecret((v) => !v)}>
                                {showSecret ? "Hide" : "Show"}
                              </button>
                            </div>
                          </div>
                        )}

                        <label className="cmd-check">
                          <input
                            type="checkbox"
                            checked={draft.setAsDefault}
                            onChange={(e) => setDraft({ ...draft, setAsDefault: e.target.checked })}
                          />
                          <span>Use as default for Command Mode ({hk.commandKeys.join(" + ")})</span>
                        </label>

                        <div className="cmd-wh-grid">
                          <label className="cmd-field">
                            <span>Authentication</span>
                            <span className="set-select-wrap cmd-full-select">
                              <select
                                className="set-select"
                                value={draft.authMode}
                                onChange={(e) => setDraft({ ...draft, authMode: e.target.value as CommandWebhookAuthMode })}
                              >
                                <option value="bearer">Bearer token (Authorization)</option>
                                <option value="header">Custom header</option>
                                <option value="hmac">HMAC-SHA256 signature</option>
                                <option value="none">None (token in URL)</option>
                              </select>
                              <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                            </span>
                          </label>

                          <label className="cmd-field">
                            <span>Payload format</span>
                            <span className="set-select-wrap cmd-full-select">
                              <select
                                className="set-select"
                                value={draft.payloadFormat}
                                onChange={(e) => setDraft({ ...draft, payloadFormat: e.target.value as CommandWebhookPayloadFormat })}
                              >
                                {PAYLOAD_OPTIONS.map((opt) => (
                                  <option key={opt.value} value={opt.value}>{opt.label}</option>
                                ))}
                              </select>
                              <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                            </span>
                          </label>
                        </div>

                        {(draft.authMode === "header" || draft.authMode === "hmac") && (
                          <div className="cmd-wh-grid">
                            <label className="cmd-field">
                              <span>{draft.authMode === "hmac" ? "Signature header" : "Header name"}</span>
                              <input
                                className="ai-input mono"
                                value={draft.authHeaderName}
                                onChange={(e) => setDraft({ ...draft, authHeaderName: e.target.value })}
                                placeholder={draft.authMode === "hmac" ? "X-Resonant-Signature" : "X-API-Key"}
                              />
                            </label>
                            {draft.authMode === "hmac" && (
                              <label className="cmd-field">
                                <span>Signature prefix</span>
                                <input
                                  className="ai-input mono"
                                  value={draft.signaturePrefix}
                                  onChange={(e) => setDraft({ ...draft, signaturePrefix: e.target.value })}
                                  placeholder="sha256="
                                />
                              </label>
                            )}
                          </div>
                        )}

                        <div className="cmd-wh-toggles">
                          <label className="cmd-check">
                            <input
                              type="checkbox"
                              checked={draft.includeContext}
                              onChange={(e) => setDraft({ ...draft, includeContext: e.target.checked })}
                            />
                            <span>Include workspace context (folder, active app, selection)</span>
                          </label>
                          <label className="cmd-check">
                            <input
                              type="checkbox"
                              checked={draft.enabled}
                              onChange={(e) => setDraft({ ...draft, enabled: e.target.checked })}
                            />
                            <span>Enabled</span>
                          </label>
                        </div>
                      </div>
                    </details>
                  </>
                )}

                {!draft.id && !pendingPairing && (
                  <details
                    className="cmd-wh-adv"
                    open={manualExpanded || Boolean(draft.url.trim())}
                    onToggle={(e) => setManualExpanded((e.currentTarget as HTMLDetailsElement).open)}
                  >
                    <summary>Or paste link, curl, JSON, or enter URL manually</summary>
                    <div className="cmd-wh-adv-body">
                      <label className="cmd-field">
                        <span>Paste link, curl, JSON, or webhook URL</span>
                        <textarea
                          className="ai-input mono cmd-snippet-in"
                          rows={2}
                          value={snippetText}
                          onChange={(e) => applyPastedSnippet(e.target.value)}
                          placeholder="Paste resonant:// link, curl command, JSON, or https://api2.cursor.sh/..."
                        />
                        {snippetError && <small className="cmd-field-err">{snippetError}</small>}
                      </label>

                      <div className="cmd-wh-grid">
                        <label className="cmd-field">
                          <span>Name</span>
                          <input
                            className="ai-input"
                            value={draft.name}
                            onChange={(e) => setDraft({ ...draft, name: e.target.value })}
                            placeholder={activePresetInfo?.defaultName ?? "My Agent"}
                            required
                          />
                        </label>

                        <label className="cmd-field">
                          <span>Spoken prefix (optional)</span>
                          <input
                            className="ai-input"
                            value={draft.triggerPrefix}
                            onChange={(e) => setDraft({ ...draft, triggerPrefix: e.target.value })}
                            placeholder="e.g. grok or fig"
                          />
                        </label>
                      </div>

                      <label className="cmd-field">
                        <span>Webhook URL</span>
                        <input
                          className="ai-input mono"
                          value={draft.url}
                          aria-invalid={draft.url.trim().length > 0 && !draftUrlCheck?.ok ? "true" : undefined}
                          onChange={(e) => {
                            const nextUrl = e.target.value;
                            const inferred = inferWebhookPresetFromUrl(nextUrl);
                            if (inferred && !draft.id && draft.preset !== inferred) {
                              const presetInfo = WEBHOOK_PRESETS.find((p) => p.id === inferred);
                              const oldInfo = WEBHOOK_PRESETS.find((p) => p.id === draft.preset);
                              const keepCustomName = Boolean(draft.name.trim() && oldInfo && draft.name.trim() !== oldInfo.defaultName);
                              setDraft({
                                ...draft,
                                url: nextUrl,
                                preset: inferred,
                                name: keepCustomName ? draft.name : (presetInfo?.defaultName ?? draft.name),
                                authMode: presetInfo?.defaultAuthMode ?? draft.authMode,
                                payloadFormat: presetInfo?.defaultPayloadFormat ?? draft.payloadFormat,
                              });
                            } else {
                              setDraft({ ...draft, url: nextUrl });
                            }
                            setDraftTestResult(null);
                            setModalError(null);
                          }}
                          placeholder={activePresetInfo?.urlPlaceholder ?? "https://..."}
                          required
                        />
                        {draft.url.trim().length > 0 && draftUrlCheck && !draftUrlCheck.ok && (
                          <small className="cmd-field-err">{draftUrlCheck.error}</small>
                        )}
                      </label>

                      {draft.authMode !== "none" && (
                        <div className="cmd-field">
                          <div className="cmd-field-label-row">
                            <span>Webhook key</span>
                          </div>
                          <div className="wr-link-acts">
                            <input
                              className="ai-input mono cmd-secret-in"
                              type={showSecret ? "text" : "password"}
                              value={draft.secret}
                              disabled={draft.clearSecret}
                              onChange={(e) => setDraft({ ...draft, secret: e.target.value, clearSecret: false })}
                              placeholder="Paste your webhook key"
                            />
                            <button type="button" className="btn g sm" onClick={() => setShowSecret((v) => !v)}>
                              {showSecret ? "Hide" : "Show"}
                            </button>
                          </div>
                        </div>
                      )}

                      <label className="cmd-check">
                        <input
                          type="checkbox"
                          checked={draft.setAsDefault}
                          onChange={(e) => setDraft({ ...draft, setAsDefault: e.target.checked })}
                        />
                        <span>Use as default for Command Mode ({hk.commandKeys.join(" + ")})</span>
                      </label>

                      <details className="cmd-adv">
                        <summary>Advanced: auth, payload &amp; headers</summary>
                        <div className="cmd-adv-body">
                          <div className="cmd-wh-grid">
                            <label className="cmd-field">
                              <span>Authentication</span>
                              <span className="set-select-wrap cmd-full-select">
                                <select
                                  className="set-select"
                                  value={draft.authMode}
                                  onChange={(e) => setDraft({ ...draft, authMode: e.target.value as CommandWebhookAuthMode })}
                                >
                                  <option value="bearer">Bearer token (Authorization)</option>
                                  <option value="header">Custom header</option>
                                  <option value="hmac">HMAC-SHA256 signature</option>
                                  <option value="none">None (token in URL)</option>
                                </select>
                                <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                              </span>
                            </label>

                            <label className="cmd-field">
                              <span>Payload format</span>
                              <span className="set-select-wrap cmd-full-select">
                                <select
                                  className="set-select"
                                  value={draft.payloadFormat}
                                  onChange={(e) => setDraft({ ...draft, payloadFormat: e.target.value as CommandWebhookPayloadFormat })}
                                >
                                  {PAYLOAD_OPTIONS.map((opt) => (
                                    <option key={opt.value} value={opt.value}>{opt.label}</option>
                                  ))}
                                </select>
                                <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                              </span>
                            </label>
                          </div>

                          {(draft.authMode === "header" || draft.authMode === "hmac") && (
                            <div className="cmd-wh-grid">
                              <label className="cmd-field">
                                <span>{draft.authMode === "hmac" ? "Signature header" : "Header name"}</span>
                                <input
                                  className="ai-input mono"
                                  value={draft.authHeaderName}
                                  onChange={(e) => setDraft({ ...draft, authHeaderName: e.target.value })}
                                  placeholder={draft.authMode === "hmac" ? "X-Resonant-Signature" : "X-API-Key"}
                                />
                              </label>
                              {draft.authMode === "hmac" && (
                                <label className="cmd-field">
                                  <span>Signature prefix</span>
                                  <input
                                    className="ai-input mono"
                                    value={draft.signaturePrefix}
                                    onChange={(e) => setDraft({ ...draft, signaturePrefix: e.target.value })}
                                    placeholder="sha256="
                                  />
                                </label>
                              )}
                            </div>
                          )}

                          <div className="cmd-wh-headers">
                            {draft.extraHeaders.map((pair, idx) => (
                              <div key={idx} className="cmd-wh-header-row">
                                <input
                                  className="ai-input mono"
                                  value={pair.key}
                                  onChange={(e) => {
                                    const next = [...draft.extraHeaders];
                                    next[idx] = { ...pair, key: e.target.value };
                                    setDraft({ ...draft, extraHeaders: next });
                                  }}
                                  placeholder="Header name (e.g. X-Thread-Id)"
                                />
                                <input
                                  className="ai-input mono"
                                  type="password"
                                  value={pair.value}
                                  onChange={(e) => {
                                    const next = [...draft.extraHeaders];
                                    next[idx] = { ...pair, value: e.target.value };
                                    setDraft({ ...draft, extraHeaders: next });
                                  }}
                                  placeholder="Value"
                                />
                                <button
                                  type="button"
                                  className="btn g sm icon cmd-rm"
                                  aria-label="Remove header"
                                  onClick={() => setDraft({ ...draft, extraHeaders: draft.extraHeaders.filter((_, i) => i !== idx) })}
                                >
                                  <Icons.trash />
                                </button>
                              </div>
                            ))}
                            <button
                              type="button"
                              className="btn s sm"
                              onClick={() => setDraft({ ...draft, extraHeaders: [...draft.extraHeaders, { key: "", value: "", saved: false }] })}
                            >
                              <Icons.plus />Add static header
                            </button>
                          </div>

                          <div className="cmd-wh-toggles">
                            <label className="cmd-check">
                              <input
                                type="checkbox"
                                checked={draft.includeContext}
                                onChange={(e) => setDraft({ ...draft, includeContext: e.target.checked })}
                              />
                              <span>Include workspace context (folder, active app, selection)</span>
                            </label>
                            <label className="cmd-check">
                              <input
                                type="checkbox"
                                checked={draft.enabled}
                                onChange={(e) => setDraft({ ...draft, enabled: e.target.checked })}
                              />
                              <span>Enabled</span>
                            </label>
                          </div>
                        </div>
                      </details>
                    </div>
                  </details>
                )}

                {Boolean(draft.id) && !pendingPairing && (
                  <>
                    <div className="cmd-wh-grid">
                      <label className="cmd-field">
                        <span>Name</span>
                        <input
                          className="ai-input"
                          value={draft.name}
                          onChange={(e) => setDraft({ ...draft, name: e.target.value })}
                          placeholder={activePresetInfo?.defaultName ?? "My Agent"}
                          required
                        />
                      </label>

                      <label className="cmd-field">
                        <span>Spoken prefix (optional)</span>
                        <input
                          className="ai-input"
                          value={draft.triggerPrefix}
                          onChange={(e) => setDraft({ ...draft, triggerPrefix: e.target.value })}
                          placeholder="e.g. grok or fig"
                        />
                      </label>
                    </div>

                    <label className="cmd-field">
                      <span>Webhook URL</span>
                      <input
                        className="ai-input mono"
                        value={draft.url}
                        aria-invalid={draft.url.trim().length > 0 && !draftUrlCheck?.ok ? "true" : undefined}
                        onChange={(e) => { setDraft({ ...draft, url: e.target.value }); setDraftTestResult(null); setModalError(null); }}
                        placeholder={activePresetInfo?.urlPlaceholder ?? "https://..."}
                        required
                      />
                      {draft.url.trim().length > 0 && draftUrlCheck && !draftUrlCheck.ok && (
                        <small className="cmd-field-err">{draftUrlCheck.error}</small>
                      )}
                    </label>

                    {draft.authMode !== "none" && (
                      <div className="cmd-field">
                        <div className="cmd-field-label-row">
                          <span>Webhook key</span>
                          {originChanged && !draft.secret.trim() ? (
                            <small className="cmd-field-err">Endpoint changed — enter a new key for this host</small>
                          ) : editingExisting?.hasSecret && !draft.clearSecret && !originChanged ? (
                            <small className="cmd-saved-hint">
                              Saved in {byPlatform("Keychain", "Windows Credential Store")}: {editingExisting.secretHint}
                            </small>
                          ) : null}
                        </div>
                        <div className="wr-link-acts">
                          <input
                            className="ai-input mono cmd-secret-in"
                            type={showSecret ? "text" : "password"}
                            value={draft.secret}
                            disabled={draft.clearSecret}
                            onChange={(e) => setDraft({ ...draft, secret: e.target.value, clearSecret: false })}
                            placeholder={
                              editingExisting?.hasSecret && !originChanged
                                ? "Leave blank to keep saved key"
                                : "Paste your webhook key"
                            }
                          />
                          <button type="button" className="btn g sm" onClick={() => setShowSecret((v) => !v)}>
                            {showSecret ? "Hide" : "Show"}
                          </button>
                          {editingExisting?.hasSecret && !originChanged && (
                            <button
                              type="button"
                              className="btn g sm"
                              onClick={() => setDraft({ ...draft, secret: "", clearSecret: !draft.clearSecret })}
                            >
                              {draft.clearSecret ? "Keep key" : "Clear"}
                            </button>
                          )}
                        </div>
                      </div>
                    )}

                    <label className="cmd-check">
                      <input
                        type="checkbox"
                        checked={draft.setAsDefault}
                        onChange={(e) => setDraft({ ...draft, setAsDefault: e.target.checked })}
                      />
                      <span>Use as default for Command Mode ({hk.commandKeys.join(" + ")})</span>
                    </label>

                    <details className="cmd-adv">
                      <summary>Advanced: auth, payload &amp; headers</summary>
                      <div className="cmd-adv-body">
                        <div className="cmd-wh-grid">
                          <label className="cmd-field">
                            <span>Authentication</span>
                            <span className="set-select-wrap cmd-full-select">
                              <select
                                className="set-select"
                                value={draft.authMode}
                                onChange={(e) => setDraft({ ...draft, authMode: e.target.value as CommandWebhookAuthMode })}
                              >
                                <option value="bearer">Bearer token (Authorization)</option>
                                <option value="header">Custom header</option>
                                <option value="hmac">HMAC-SHA256 signature</option>
                                <option value="none">None (token in URL)</option>
                              </select>
                              <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                            </span>
                          </label>

                          <label className="cmd-field">
                            <span>Payload format</span>
                            <span className="set-select-wrap cmd-full-select">
                              <select
                                className="set-select"
                                value={draft.payloadFormat}
                                onChange={(e) => setDraft({ ...draft, payloadFormat: e.target.value as CommandWebhookPayloadFormat })}
                              >
                                {PAYLOAD_OPTIONS.map((opt) => (
                                  <option key={opt.value} value={opt.value}>{opt.label}</option>
                                ))}
                              </select>
                              <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
                            </span>
                          </label>
                        </div>

                        {(draft.authMode === "header" || draft.authMode === "hmac") && (
                          <div className="cmd-wh-grid">
                            <label className="cmd-field">
                              <span>{draft.authMode === "hmac" ? "Signature header" : "Header name"}</span>
                              <input
                                className="ai-input mono"
                                value={draft.authHeaderName}
                                onChange={(e) => setDraft({ ...draft, authHeaderName: e.target.value })}
                                placeholder={draft.authMode === "hmac" ? "X-Resonant-Signature" : "X-API-Key"}
                              />
                            </label>
                            {draft.authMode === "hmac" && (
                              <label className="cmd-field">
                                <span>Signature prefix</span>
                                <input
                                  className="ai-input mono"
                                  value={draft.signaturePrefix}
                                  onChange={(e) => setDraft({ ...draft, signaturePrefix: e.target.value })}
                                  placeholder="sha256="
                                />
                              </label>
                            )}
                          </div>
                        )}

                        <div className="cmd-wh-headers">
                          {draft.extraHeaders.map((pair, idx) => (
                            <div key={idx} className="cmd-wh-header-row">
                              <input
                                className="ai-input mono"
                                value={pair.key}
                                readOnly={Boolean(pair.saved)}
                                onChange={(e) => {
                                  if (pair.saved) return;
                                  const next = [...draft.extraHeaders];
                                  next[idx] = { ...pair, key: e.target.value };
                                  setDraft({ ...draft, extraHeaders: next });
                                }}
                                placeholder="Header name (e.g. X-Thread-Id)"
                              />
                              <input
                                className="ai-input mono"
                                type="password"
                                value={pair.value}
                                onChange={(e) => {
                                  const next = [...draft.extraHeaders];
                                  next[idx] = { ...pair, value: e.target.value };
                                  setDraft({ ...draft, extraHeaders: next });
                                }}
                                placeholder={
                                  pair.saved && !originChanged
                                    ? "Saved — leave blank to keep"
                                    : pair.saved && originChanged
                                      ? "Re-enter value for new endpoint"
                                      : "Value"
                                }
                              />
                              <button
                                type="button"
                                className="btn g sm icon cmd-rm"
                                aria-label="Remove header"
                                onClick={() => setDraft({ ...draft, extraHeaders: draft.extraHeaders.filter((_, i) => i !== idx) })}
                              >
                                <Icons.trash />
                              </button>
                            </div>
                          ))}
                          <button
                            type="button"
                            className="btn s sm"
                            onClick={() => setDraft({ ...draft, extraHeaders: [...draft.extraHeaders, { key: "", value: "", saved: false }] })}
                          >
                            <Icons.plus />Add static header
                          </button>
                        </div>

                        <div className="cmd-wh-toggles">
                          <label className="cmd-check">
                            <input
                              type="checkbox"
                              checked={draft.includeContext}
                              onChange={(e) => setDraft({ ...draft, includeContext: e.target.checked })}
                            />
                            <span>Include workspace context (folder, active app, selection)</span>
                          </label>
                          <label className="cmd-check">
                            <input
                              type="checkbox"
                              checked={draft.enabled}
                              onChange={(e) => setDraft({ ...draft, enabled: e.target.checked })}
                            />
                            <span>Enabled</span>
                          </label>
                        </div>
                      </div>
                    </details>
                  </>
                )}

                {draftTestResult && (
                  <div className={"cmd-wh-status " + (draftTestResult.ok ? "ok" : "err")} role="status">
                    <span>{draftTestResult.ok ? "✓ " : ""}{draftTestResult.message} ({draftTestResult.latencyMs} ms)</span>
                    {draftTestResult.responsePreview && <span className="cmd-wh-preview">{draftTestResult.responsePreview}</span>}
                  </div>
                )}

                <div className="dlg-a cmd-dlg-foot">
                  {pendingPairing ? (
                    draftTestResult && !draftTestResult.ok ? (
                      <button
                        type="button"
                        className="btn g sm"
                        disabled={savingWebhook || verifyingConnect || !draft.name.trim() || !draftUrlCheck?.ok}
                        onClick={() => void saveWebhook(false)}
                      >
                        Save anyway
                      </button>
                    ) : <span />
                  ) : (Boolean(draft.id) || manualExpanded || Boolean(draft.url.trim())) ? (
                    <button
                      type="button"
                      className="btn s sm"
                      disabled={testingDraft || !draft.url.trim()}
                      onClick={() => void testDraftWebhook()}
                    >
                      {testingDraft ? "Testing…" : "Test"}
                    </button>
                  ) : <span />}

                  <div className="wr-link-acts">
                    <button type="button" className="btn g sm" onClick={closeEditor}>Cancel</button>
                    {pendingPairing ? (
                      !pendingPairing.hasSecret
                      && draft.authMode !== "none"
                      && !draft.secret.trim()
                      && !(editingExisting?.hasSecret && !originChanged && !draft.clearSecret) ? (
                        <button
                          type="submit"
                          className="btn p sm"
                          disabled={verifyingConnect || savingWebhook || !draft.name.trim() || !draftUrlCheck?.ok}
                        >
                          {verifyingConnect ? "Connecting…" : "Paste key & Connect"}
                        </button>
                      ) : (
                        <button
                          type="submit"
                          className="btn p sm"
                          disabled={verifyingConnect || savingWebhook || !draft.name.trim() || !draftUrlCheck?.ok || needsNewSecretForEndpoint}
                        >
                          {verifyingConnect ? "Verifying…" : "Verify & Connect"}
                        </button>
                      )
                    ) : (Boolean(draft.id) || manualExpanded || Boolean(draft.url.trim())) ? (
                      <button
                        type="submit"
                        className="btn p sm"
                        disabled={savingWebhook || !draft.name.trim() || !draftUrlCheck?.ok || needsNewSecretForEndpoint}
                      >
                        {savingWebhook ? "Saving…" : "Save"}
                      </button>
                    ) : null}
                  </div>
                </div>
              </form>
            )}
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
    </section>
  );
}
