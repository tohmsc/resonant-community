import { useEffect, useSyncExternalStore } from "react";
import { call, type HomeSnapshot } from "./bridge";

// First-visit welcome cards. Each section has one card; closing it is
// remembered in Settings (`welcomeCardsDismissed`, a UserDefaults list in
// Swift), so it stays closed across launches and windows.

export const WELCOME_CARDS = ["home", "vault", "folders", "companies", "people", "tags"] as const;
export type WelcomeCardId = (typeof WELCOME_CARDS)[number];

/** Home's welcome is for a new vault. With this many captures or more you've clearly
 *  found your way around, so an upgrade doesn't greet a long-time user as new. */
export const YOUNG_VAULT_MAX_ITEMS = 50;

export function isYoungVault(counts: HomeSnapshot["counts"] | null | undefined): boolean {
  if (!counts) return false;
  const total = (counts.dictation ?? 0) + (counts.meeting ?? 0) + (counts.memo ?? 0) + (counts.command ?? 0);
  return total < YOUNG_VAULT_MAX_ITEMS;
}

/** Whatever Swift sent, as a clean list of ids. Unknown ids are kept: a newer build
 *  may have written them, and dropping them would bring those cards back there. */
export function parseDismissed(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  const out: string[] = [];
  for (const v of raw) {
    if (typeof v !== "string") continue;
    const id = v.trim();
    if (id && !out.includes(id)) out.push(id);
  }
  return out;
}

/** The list to save after closing `id`: the old list plus `id`, once. */
export function withDismissed(current: readonly string[], id: WelcomeCardId): string[] {
  return current.includes(id) ? [...current] : [...current, id];
}

export interface WelcomeState {
  /** False until Settings answered; cards stay hidden until then so a closed one never flashes. */
  loaded: boolean;
  dismissed: readonly string[];
}

export interface WelcomeStore {
  get: () => WelcomeState;
  subscribe: (fn: () => void) => () => void;
  /** Reads Settings once; later calls reuse the first answer. */
  load: () => Promise<void>;
  dismiss: (id: WelcomeCardId) => Promise<void>;
  isOpen: (id: WelcomeCardId) => boolean;
}

export function createWelcomeStore(io: {
  read: () => Promise<unknown>;
  write: (ids: string[]) => Promise<unknown>;
}): WelcomeStore {
  let state: WelcomeState = { loaded: false, dismissed: [] };
  let loading: Promise<void> | null = null;
  const listeners = new Set<() => void>();
  const set = (next: WelcomeState) => {
    state = next;
    listeners.forEach((fn) => fn());
  };
  const store: WelcomeStore = {
    get: () => state,
    subscribe: (fn) => {
      listeners.add(fn);
      return () => listeners.delete(fn);
    },
    load: () => {
      loading ??= io
        .read()
        .then((raw) => parseDismissed(raw))
        // No answer (an older build, a bridge error): show nothing rather than risk
        // re-showing a card someone closed.
        .catch(() => [...WELCOME_CARDS] as string[])
        // A card closed while Settings was loading stays closed.
        .then((ids) => set({ loaded: true, dismissed: [...new Set([...ids, ...state.dismissed])] }));
      return loading;
    },
    dismiss: async (id) => {
      if (state.dismissed.includes(id)) return;
      const next = withDismissed(state.dismissed, id);
      set({ ...state, dismissed: next });
      try {
        await io.write(next);
      } catch {
        // Closed for this session either way; it may come back next launch.
      }
    },
    isOpen: (id) => state.loaded && !state.dismissed.includes(id),
  };
  return store;
}

export const welcomeStore = createWelcomeStore({
  read: () => call("settings.full").then((s) => s?.welcomeCardsDismissed),
  write: (ids) => call("settings.update", { patch: { welcomeCardsDismissed: ids } }),
});

/** Whether `id`'s welcome card shows, and how to close it for good. */
export function useWelcome(id: WelcomeCardId, store: WelcomeStore = welcomeStore): { open: boolean; dismiss: () => void } {
  const state = useSyncExternalStore(store.subscribe, store.get, store.get);
  useEffect(() => {
    void store.load();
  }, [store]);
  return {
    open: state.loaded && !state.dismissed.includes(id),
    dismiss: () => void store.dismiss(id),
  };
}
