import { isNative } from "./bridge";

export function currentBridgeTransport(): unknown {
  if (typeof window !== "undefined") {
    return window.webkit?.messageHandlers?.resonant ?? (isNative ? "native" : null);
  }
  return isNative ? "native" : null;
}

export type BridgeFetchOptions = boolean | { force?: boolean; maxAgeMs?: number };

export interface BridgeCache<T> {
  peek(): T | null;
  ageMs(): number;
  fetch(options: BridgeFetchOptions, loader: () => Promise<T>): Promise<T>;
  prime(value: T): void;
  invalidate(): void;
}

/** Generation-aware TTL + single-flight cache so older bridge responses never overwrite newer forced or primed results. */
export function createBridgeCache<T>(defaultTtlMs: number): BridgeCache<T> {
  let transport: unknown = undefined;
  let generation = 0;
  let cached: T | null = null;
  let cachedAt = 0;
  let inFlight: Promise<T> | null = null;

  function resetIfTransportChanged(): unknown {
    const current = currentBridgeTransport();
    if (current !== transport) {
      transport = current;
      generation += 1;
      cached = null;
      cachedAt = 0;
      inFlight = null;
    }
    return current;
  }

  function invalidate(): void {
    resetIfTransportChanged();
    generation += 1;
    cached = null;
    cachedAt = 0;
    inFlight = null;
  }

  function prime(value: T): void {
    resetIfTransportChanged();
    generation += 1;
    cached = value;
    cachedAt = Date.now();
    inFlight = null;
  }

  function ageMs(): number {
    resetIfTransportChanged();
    return cached !== null ? Date.now() - cachedAt : Infinity;
  }

  function fetch(options: BridgeFetchOptions, loader: () => Promise<T>): Promise<T> {
    const force = typeof options === "boolean" ? options : Boolean(options.force);
    const maxAgeMs = typeof options === "boolean" ? defaultTtlMs : (options.maxAgeMs ?? defaultTtlMs);
    const reqTransport = resetIfTransportChanged();
    if (!force && cached !== null && Date.now() - cachedAt < maxAgeMs) {
      return Promise.resolve(cached);
    }
    if (!force && inFlight) {
      return inFlight;
    }
    if (force) {
      generation += 1;
    }
    const reqGeneration = generation;
    const p = loader()
      .then((value) => {
        if (currentBridgeTransport() === reqTransport && generation === reqGeneration) {
          cached = value;
          cachedAt = Date.now();
        }
        return value;
      })
      .finally(() => {
        if (inFlight === p) {
          inFlight = null;
        }
      });
    inFlight = p;
    return p;
  }

  function peek(): T | null {
    resetIfTransportChanged();
    return cached;
  }

  return { peek, ageMs, fetch, prime, invalidate };
}
