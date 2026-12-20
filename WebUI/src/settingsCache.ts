import { call, type FullSettings, type WritingStyleRule } from "./bridge";
import { createBridgeCache, currentBridgeTransport } from "./bridgeCache";

export type SettingsPatch = Partial<Record<string, boolean | number | string | string[] | WritingStyleRule[] | null>>;
export type SettingsPatchInput = SettingsPatch | ((current: FullSettings) => SettingsPatch | null);

const fullSettingsCache = createBridgeCache<FullSettings>(1500);
const listeners = new Set<(next: FullSettings) => void>();
const errorListeners = new Set<(err: unknown) => void>();

let activeTransport: unknown = undefined;
let epoch = 0;
let readGen = 0;
let pendingSeq = 0;
let inFlightCount = 0;
let needsRecoveryReload = false;
let latestSettings: FullSettings | null = null;
let lastCommitted: FullSettings | null = null;
let writeChain: Promise<void> = Promise.resolve();

function syncTransport(): void {
  const current = currentBridgeTransport();
  if (current !== activeTransport) {
    activeTransport = current;
    epoch += 1;
    readGen += 1;
    pendingSeq = 0;
    inFlightCount = 0;
    needsRecoveryReload = false;
    latestSettings = null;
    lastCommitted = null;
    writeChain = Promise.resolve();
  }
}

function notifyListeners(next: FullSettings): void {
  for (const listener of listeners) listener(next);
}

function notifyErrorListeners(err: unknown): void {
  for (const listener of errorListeners) listener(err);
}

export function subscribeFullSettings(listener: (next: FullSettings) => void): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function subscribeFullSettingsErrors(listener: (err: unknown) => void): () => void {
  errorListeners.add(listener);
  return () => {
    errorListeners.delete(listener);
  };
}

export function peekLatestFullSettings(): FullSettings | null {
  syncTransport();
  return latestSettings ?? fullSettingsCache.peek();
}

export function invalidateFullSettingsCache(): void {
  syncTransport();
  readGen += 1;
  fullSettingsCache.invalidate();
  if (inFlightCount === 0) {
    latestSettings = null;
    lastCommitted = null;
  }
}

export function primeFullSettingsCache(next: FullSettings): void {
  syncTransport();
  readGen += 1;
  lastCommitted = next;
  latestSettings = next;
  fullSettingsCache.prime(next);
  notifyListeners(next);
}

export function settingsCacheAgeMs(): number {
  return fullSettingsCache.ageMs();
}

export function fetchFullSettings(opts?: { force?: boolean; maxAgeMs?: number }): Promise<FullSettings> {
  syncTransport();
  if (inFlightCount > 0) {
    if (!opts?.force && latestSettings !== null) {
      return Promise.resolve(latestSettings);
    }
    const seqAtWait = pendingSeq;
    return writeChain.then(() => fetchFreshOrLatest(opts, seqAtWait));
  }
  return fetchFreshOrLatest(opts, pendingSeq);
}

function fetchFreshOrLatest(
  opts: { force?: boolean; maxAgeMs?: number } | undefined,
  seqAtStart: number,
): Promise<FullSettings> {
  const fetchEpoch = epoch;
  if (opts?.force) readGen += 1;
  const genAtStart = readGen;
  return fullSettingsCache
    .fetch(
      { force: opts?.force, maxAgeMs: opts?.maxAgeMs },
      () => call("settings.full"),
    )
    .then((res) => {
      if (epoch !== fetchEpoch || readGen !== genAtStart) {
        return latestSettings ?? res;
      }
      if (pendingSeq === seqAtStart) {
        lastCommitted = res;
        latestSettings = res;
      }
      return latestSettings ?? res;
    });
}

function applyOptimisticPatch(base: FullSettings | null, patch: SettingsPatch): void {
  if (!base) return;
  readGen += 1;
  const optimistic: FullSettings = { ...base, ...patch };
  latestSettings = optimistic;
  fullSettingsCache.prime(optimistic);
  notifyListeners(optimistic);
}

export function enqueueFullSettingsUpdate(patchInput: SettingsPatchInput): Promise<void> {
  syncTransport();
  const base = peekLatestFullSettings();
  const previewPatch = typeof patchInput === "function" ? (base ? patchInput(base) : null) : patchInput;
  const writeEpoch = epoch;
  const seq = ++pendingSeq;
  inFlightCount += 1;
  if (previewPatch) applyOptimisticPatch(base, previewPatch);

  const run = async () => {
    try {
      if (epoch !== writeEpoch) return;
      await executeQueuedWrite(patchInput, seq, writeEpoch);
    } finally {
      if (epoch === writeEpoch) inFlightCount = Math.max(0, inFlightCount - 1);
    }
  };
  const queued = writeChain.then(run, run);
  writeChain = queued;
  return queued;
}

async function loadCommittedBase(writeEpoch: number): Promise<FullSettings | null> {
  readGen += 1;
  const genAtLoad = readGen;
  try {
    const fresh = await fullSettingsCache.fetch({ force: true }, () => call("settings.full"));
    if (epoch !== writeEpoch) return null;
    if (readGen === genAtLoad) lastCommitted = fresh;
    return fresh;
  } catch (err) {
    if (epoch === writeEpoch) notifyErrorListeners(err);
    return null;
  }
}

async function handleSkippedQueuedWrite(
  seq: number,
  writeEpoch: number,
  committed: FullSettings,
): Promise<void> {
  if (seq !== pendingSeq) return;
  if (needsRecoveryReload) {
    needsRecoveryReload = false;
    await recoverAfterWriteFailure(seq, writeEpoch);
    return;
  }
  readGen += 1;
  fullSettingsCache.prime(committed);
  latestSettings = committed;
  notifyListeners(committed);
}

async function executeQueuedWrite(
  patchInput: SettingsPatchInput,
  seq: number,
  writeEpoch: number,
): Promise<void> {
  if (typeof patchInput !== "function") {
    await executeSettingsWrite(patchInput, seq, writeEpoch);
    return;
  }
  const committed = lastCommitted ?? (await loadCommittedBase(writeEpoch));
  if (epoch !== writeEpoch || !committed) return;
  const patch = patchInput(committed);
  if (!patch) {
    await handleSkippedQueuedWrite(seq, writeEpoch, committed);
    return;
  }
  if (seq === pendingSeq) applyOptimisticPatch(committed, patch);
  await executeSettingsWrite(patch, seq, writeEpoch);
}

async function recoverAfterWriteFailure(seq: number, writeEpoch: number): Promise<void> {
  readGen += 1;
  const genAtReload = readGen;
  latestSettings = lastCommitted;
  fullSettingsCache.invalidate();
  if (lastCommitted) {
    fullSettingsCache.prime(lastCommitted);
    notifyListeners(lastCommitted);
  }
  try {
    const fresh = await fullSettingsCache.fetch({ force: true }, () => call("settings.full"));
    if (epoch !== writeEpoch || readGen !== genAtReload) return;
    lastCommitted = fresh;
    if (seq === pendingSeq) {
      latestSettings = fresh;
      notifyListeners(fresh);
    }
  } catch (reloadErr) {
    console.warn("Failed to reload settings after save error", reloadErr);
  }
}

async function executeSettingsWrite(
  patch: SettingsPatch,
  seq: number,
  writeEpoch: number,
): Promise<void> {
  try {
    const next = await call("settings.update", { patch });
    if (epoch !== writeEpoch) return;
    needsRecoveryReload = false;
    readGen += 1;
    lastCommitted = next;
    if (seq === pendingSeq) {
      fullSettingsCache.prime(next);
      latestSettings = next;
      notifyListeners(next);
    }
    dispatchEvent(new Event("resonant:settings-changed"));
  } catch (err) {
    if (epoch !== writeEpoch) return;
    notifyErrorListeners(err);
    if (seq === pendingSeq) {
      needsRecoveryReload = false;
      await recoverAfterWriteFailure(seq, writeEpoch);
    } else {
      needsRecoveryReload = true;
    }
  }
}
