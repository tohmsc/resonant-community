import { useEffect, useState } from "react";
import { call } from "../bridge";
import { emailDomain } from "./faceIdentity";

// Images Swift resolves for faces, batched per animation frame (capped at
// Swift's per-call limits: 64 emails for icons.people, 48 domains for
// icons.domains) so a list of 40 rows asks once.

const MAX_PEOPLE_BATCH = 64;
const MAX_DOMAIN_BATCH = 48;
/** Missing keys (including transient per-email Gravatar errors) retry after 60s. */
export const NEGATIVE_TTL_MS = 60_000;

type Fetcher = (keys: string[]) => Promise<Record<string, string>>;

interface CacheEntry {
  url: string | null;
  expiresAt: number;
}

interface IconBatch {
  observe: (key: string, notify: () => void) => () => void;
  first: (keys: readonly string[]) => string | null;
  subscribe: (fn: () => void) => () => void;
  clear: () => void;
}

function createIconBatch(label: string, fetcher: Fetcher, maxBatch: number): IconBatch {
  const cache = new Map<string, CacheEntry>();
  const keyListeners = new Map<string, Set<() => void>>();
  const retryTimers = new Map<string, ReturnType<typeof setTimeout>>();
  const subscribers = new Set<() => void>();
  const inFlight = new Set<string>();
  let queued = new Set<string>();
  let scheduled = false;
  let generation = 0;

  function clearRetryTimer(key: string) {
    const timer = retryTimers.get(key);
    if (timer !== undefined) {
      clearTimeout(timer);
      retryTimers.delete(key);
    }
  }

  function scheduleFlush() {
    if (scheduled || queued.size === 0) return;
    scheduled = true;
    requestAnimationFrame(() => void flush());
  }

  function armRetry(key: string, expiresAt: number) {
    if (!keyListeners.get(key)?.size || retryTimers.has(key) || inFlight.has(key) || cache.get(key)?.url) return;
    const gen = generation;
    const delay = Math.max(0, expiresAt - Date.now());
    retryTimers.set(key, setTimeout(() => {
      retryTimers.delete(key);
      if (gen !== generation || !keyListeners.get(key)?.size || inFlight.has(key) || cache.get(key)?.url) return;
      queued.add(key);
      scheduleFlush();
    }, delay));
  }

  function markChunkFailed(chunk: string[], now: number) {
    for (const k of chunk) {
      inFlight.delete(k);
      const existing = cache.get(k);
      if (existing && existing.url === null) cache.delete(k);
      if (!existing?.url) armRetry(k, now + NEGATIVE_TTL_MS);
      keyListeners.get(k)?.forEach((fn) => fn());
    }
  }

  function applyChunkResult(chunk: string[], result: Record<string, string>, now: number) {
    for (const k of chunk) {
      inFlight.delete(k);
      const hit = result[k];
      if (hit) {
        clearRetryTimer(k);
        cache.set(k, { url: hit, expiresAt: Number.POSITIVE_INFINITY });
      } else if (!cache.get(k)?.url) {
        const expiresAt = now + NEGATIVE_TTL_MS;
        cache.set(k, { url: null, expiresAt });
        armRetry(k, expiresAt);
      }
      keyListeners.get(k)?.forEach((fn) => fn());
    }
  }

  async function flushChunk(chunk: string[], gen: number) {
    let result: Record<string, string> = {};
    let failed = false;
    try {
      result = await fetcher(chunk);
    } catch (err) {
      failed = true;
      // Leave keys uncached on transient RPC failure and rearm retry so mounted faces recover once online.
      console.warn(`[faces] ${label} lookup failed`, err);
    }
    if (gen !== generation) return;
    if (failed) markChunkFailed(chunk, Date.now());
    else applyChunkResult(chunk, result, Date.now());
  }

  async function flush() {
    const gen = generation;
    const keys = [...queued].filter((k) => !inFlight.has(k));
    queued = new Set();
    scheduled = false;
    if (keys.length === 0) return;
    for (const k of keys) inFlight.add(k);
    const chunks: string[][] = [];
    for (let i = 0; i < keys.length; i += maxBatch) {
      chunks.push(keys.slice(i, i + maxBatch));
    }
    await Promise.all(chunks.map((chunk) => flushChunk(chunk, gen)));
  }

  function observe(key: string, notify: () => void): () => void {
    let listeners = keyListeners.get(key);
    if (!listeners) {
      listeners = new Set();
      keyListeners.set(key, listeners);
    }
    listeners.add(notify);
    const cached = cache.get(key);
    if (!cached || (cached.url === null && Date.now() >= cached.expiresAt)) {
      clearRetryTimer(key);
      if (!inFlight.has(key)) {
        queued.add(key);
        scheduleFlush();
      }
    } else if (cached.url === null) {
      armRetry(key, cached.expiresAt);
    }
    return () => {
      const active = keyListeners.get(key);
      if (!active) return;
      active.delete(notify);
      if (active.size === 0) {
        keyListeners.delete(key);
        clearRetryTimer(key);
      }
    };
  }

  function first(keys: readonly string[]): string | null {
    for (const k of keys) {
      const hit = cache.get(k);
      if (hit && hit.url) return hit.url;
    }
    return null;
  }

  function subscribe(fn: () => void): () => void {
    subscribers.add(fn);
    return () => { subscribers.delete(fn); };
  }

  function clear() {
    generation += 1;
    cache.clear();
    inFlight.clear();
    queued = new Set();
    scheduled = false;
    for (const timer of retryTimers.values()) clearTimeout(timer);
    retryTimers.clear();
    subscribers.forEach((fn) => fn());
  }

  return { observe, first, subscribe, clear };
}

const people = createIconBatch("people", (emails) => call("icons.people", { emails }), MAX_PEOPLE_BATCH);
const sites = createIconBatch("domains", (domains) => call("icons.domains", { domains }), MAX_DOMAIN_BATCH);

/** Drops cached person photos and re-queries mounted faces (e.g. after toggling Gravatar lookup). */
export function invalidatePersonPhotos(): void {
  people.clear();
}

function useBatched(batch: IconBatch, keys: readonly string[]): string | null {
  const signature = keys.join("\n");
  const [{ rev }, setRender] = useState({ rev: 0, tick: 0 });
  useEffect(
    () => batch.subscribe(() => setRender((s) => ({ rev: s.rev + 1, tick: s.tick }))),
    [batch],
  );
  useEffect(() => {
    if (!signature) return;
    let live = true;
    const notify = () => { if (live) setRender((s) => ({ rev: s.rev, tick: s.tick + 1 })); };
    const cleanups = signature.split("\n").map((k) => batch.observe(k, notify));
    return () => {
      live = false;
      cleanups.forEach((off) => off());
    };
  }, [batch, signature, rev]);
  return batch.first(keys);
}

/** The first photo Swift has for any of these (normalised) emails. */
export const usePersonPhoto = (emails: readonly string[]) => useBatched(people, emails);
/** The first cached site icon for any of these work domains. */
export const useSiteIcon = (domains: readonly string[]) => useBatched(sites, domains);

/** A company's site icon from an email address (null for personal mail). */
export function useDomainIcon(email: string | null | undefined): string | null {
  const domain = emailDomain(email);
  return useSiteIcon(domain ? [domain] : []);
}

// ---------------------------------------------------------------- site icon fit

// How a square site icon sits in a round face. Icons that are already round or
// have clear corners (Speedinvest's dot) fill the circle; full-bleed squares and
// wide marks would lose their corners, so they sit inset on white.
const N = 32;
const at = (d: Uint8ClampedArray, i: number) => d[i] ?? 0;
const isLight = (d: Uint8ClampedArray, i: number) => at(d, i) > 235 && at(d, i + 1) > 235 && at(d, i + 2) > 235;
const inkAt = (d: Uint8ClampedArray, x: number, y: number, alpha: number) => {
  const i = (y * N + x) * 4;
  return at(d, i + 3) > alpha && !isLight(d, i);
};

/** A solid tile (ink in all four inset corners) reads as a round badge when cropped. */
function isSolidTile(d: Uint8ClampedArray): boolean {
  return [[4, 4], [N - 5, 4], [4, N - 5], [N - 5, N - 5]].every(([x = 0, y = 0]) => inkAt(d, x, y, 200));
}

function clippedInk(d: Uint8ClampedArray): number {
  let clipped = 0;
  const r2 = (N / 2 - 0.5) ** 2;
  for (let y = 0; y < N; y++) {
    for (let x = 0; x < N; x++) {
      const dx = x + 0.5 - N / 2, dy = y + 0.5 - N / 2;
      if (dx * dx + dy * dy > r2 && inkAt(d, x, y, 40)) clipped++;
    }
  }
  return clipped;
}

export function fitsCircle(d: Uint8ClampedArray): boolean {
  return isSolidTile(d) || clippedInk(d) < 6;
}

function pixelsOf(img: HTMLImageElement): Uint8ClampedArray | null {
  const c = document.createElement("canvas");
  c.width = c.height = N;
  const ctx = c.getContext("2d", { willReadFrequently: true });
  if (!ctx) return null;
  ctx.drawImage(img, 0, 0, N, N);
  return ctx.getImageData(0, 0, N, N).data;
}

const fits = new Map<string, boolean>();
const fitInFlight = new Map<string, Promise<boolean>>();

function measureFit(src: string): Promise<boolean> {
  const cached = fits.get(src);
  if (cached !== undefined) return Promise.resolve(cached);
  const pending = fitInFlight.get(src);
  if (pending) return pending;
  const p = new Promise<boolean>((resolve) => {
    const img = new Image();
    img.onload = () => {
      try {
        const d = pixelsOf(img);
        resolve(d ? fitsCircle(d) : false);
      } catch (err) {
        console.warn("[faces] could not measure site icon", err);
        resolve(false);
      }
    };
    img.onerror = () => resolve(false);
    img.src = src;
  }).then((v) => {
    fits.set(src, v);
    fitInFlight.delete(src);
    return v;
  });
  fitInFlight.set(src, p);
  return p;
}

/** null while measuring; true = fill the circle, false = sit inset. */
export function useFit(src: string | null): boolean | null {
  const [, bump] = useState(0);
  useEffect(() => {
    if (!src || fits.has(src)) return;
    let live = true;
    void measureFit(src).then(() => { if (live) bump((n) => n + 1); });
    return () => { live = false; };
  }, [src]);
  return src ? fits.get(src) ?? null : null;
}
