import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";
import { createWelcomeStore, isYoungVault, parseDismissed, withDismissed, WELCOME_CARDS, YOUNG_VAULT_MAX_ITEMS } from "../welcome";
import { hotkeyInfo } from "../hotkeys";
import { weekChart } from "../screens/Insights";
import { mock } from "../mockBridge";
import type { FullSettings } from "../bridge";

// First-visit welcome cards: which show, and that closing one is remembered.

const deferred = <T,>() => {
  let resolve!: (v: T) => void;
  let reject!: (e: unknown) => void;
  const promise = new Promise<T>((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
};

describe("dismissed list", () => {
  it("parses whatever Swift sends into unique, trimmed ids", () => {
    expect(parseDismissed(undefined)).toEqual([]);
    expect(parseDismissed("home")).toEqual([]);
    expect(parseDismissed(["home", " vault ", "home", 3, null, ""])).toEqual(["home", "vault"]);
  });

  it("keeps ids it doesn't know, so a newer build's choices survive", () => {
    expect(parseDismissed(["home", "inbox"])).toEqual(["home", "inbox"]);
    expect(withDismissed(["inbox"], "vault")).toEqual(["inbox", "vault"]);
  });

  it("adds a card once", () => {
    expect(withDismissed([], "home")).toEqual(["home"]);
    expect(withDismissed(["home"], "home")).toEqual(["home"]);
  });
});

describe("young vault", () => {
  it("greets a new vault on Home and not a long-time user's", () => {
    expect(isYoungVault(null)).toBe(false);
    expect(isYoungVault({ dictation: 0, meeting: 0, memo: 0 })).toBe(true);
    expect(isYoungVault({ dictation: YOUNG_VAULT_MAX_ITEMS - 2, meeting: 1, memo: 0, command: 0 })).toBe(true);
    expect(isYoungVault({ dictation: YOUNG_VAULT_MAX_ITEMS - 2, meeting: 1, memo: 0, command: 1 })).toBe(false);
    expect(isYoungVault({ dictation: 214, meeting: 31, memo: 12 })).toBe(false);
  });
});

describe("welcome store", () => {
  it("shows nothing until Settings answers, then every card not closed", async () => {
    const read = deferred<unknown>();
    const store = createWelcomeStore({ read: () => read.promise, write: vi.fn(async () => undefined) });
    const loading = store.load();
    expect(store.get().loaded).toBe(false);
    expect(WELCOME_CARDS.some((id) => store.isOpen(id))).toBe(false);
    read.resolve(["vault"]);
    await loading;
    expect(store.isOpen("home")).toBe(true);
    expect(store.isOpen("vault")).toBe(false);
  });

  it("reads Settings once", async () => {
    const read = vi.fn(async () => []);
    const store = createWelcomeStore({ read, write: vi.fn(async () => undefined) });
    await Promise.all([store.load(), store.load()]);
    await store.load();
    expect(read).toHaveBeenCalledTimes(1);
  });

  it("closing a card hides it at once and saves the whole list", async () => {
    const write = vi.fn(async (_ids: string[]) => undefined);
    const store = createWelcomeStore({ read: async () => ["home"], write });
    await store.load();
    const seen: boolean[] = [];
    store.subscribe(() => seen.push(store.isOpen("folders")));
    await store.dismiss("folders");
    expect(seen).toEqual([false]);
    expect(store.isOpen("folders")).toBe(false);
    expect(write).toHaveBeenCalledWith(["home", "folders"]);
  });

  it("doesn't save again for a card already closed", async () => {
    const write = vi.fn(async () => undefined);
    const store = createWelcomeStore({ read: async () => ["tags"], write });
    await store.load();
    await store.dismiss("tags");
    expect(write).not.toHaveBeenCalled();
  });

  it("keeps a card closed for the session when saving fails", async () => {
    const store = createWelcomeStore({ read: async () => [], write: async () => { throw new Error("bridge down"); } });
    await store.load();
    await expect(store.dismiss("people")).resolves.toBeUndefined();
    expect(store.isOpen("people")).toBe(false);
  });

  it("keeps a card closed while Settings was still loading", async () => {
    const read = deferred<unknown>();
    const write = vi.fn(async (_ids: string[]) => undefined);
    const store = createWelcomeStore({ read: () => read.promise, write });
    const loading = store.load();
    await store.dismiss("companies");
    read.resolve(["home"]);
    await loading;
    expect(store.get().dismissed).toEqual(expect.arrayContaining(["home", "companies"]));
    expect(store.isOpen("companies")).toBe(false);
  });

  it("shows no card when Settings can't be read, rather than re-show a closed one", async () => {
    const store = createWelcomeStore({ read: async () => { throw new Error("no bridge"); }, write: vi.fn(async () => undefined) });
    await store.load();
    expect(store.get().loaded).toBe(true);
    expect(WELCOME_CARDS.some((id) => store.isOpen(id))).toBe(false);
  });

  it("round-trips through the mock bridge's Settings", async () => {
    const store = createWelcomeStore({
      read: () => mock("settings.full", undefined).then((s) => (s as FullSettings).welcomeCardsDismissed),
      write: (ids) => mock("settings.update", { patch: { welcomeCardsDismissed: ids } }),
    });
    await store.load();
    await store.dismiss("vault");
    const after = (await mock("settings.full", undefined)) as FullSettings;
    expect(after.welcomeCardsDismissed).toContain("vault");
  });
});

describe("Swift persists the list", () => {
  const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
  const bridge = readFileSync(join(repoRoot, "Sources/Resonant/UI/WebMain/WebUIBridge+SettingsAndMCP.swift"), "utf8");
  const settings = readFileSync(join(repoRoot, "Sources/Resonant/Settings/SettingsManager.swift"), "utf8");

  it("sends it in FullSettings and accepts it in settings.update", () => {
    expect(bridge).toMatch(/var welcomeCardsDismissed: \[String\]/);
    expect(bridge).toMatch(/welcomeCardsDismissed: settings\.welcomeCardsDismissed/);
    expect(bridge).toMatch(/patch\["welcomeCardsDismissed"\] as\? \[String\]/);
  });

  it("stores it in UserDefaults and saves it at quit", () => {
    expect(settings).toMatch(/Key<\[String\]>\("welcomeCardsDismissed"/);
    expect(settings).toMatch(/"welcomeCardsDismissed",/);
    expect(settings).toMatch(/Defaults\[\.welcomeCardsDismissed\] = welcomeCardsDismissed/);
  });
});

describe("welcome shortcuts", () => {
  it("lists the command chord only when it's on", () => {
    const base = { hotkeyTrigger: "fn", hotkeyTriggerLabel: "fn (Globe)", hotkeyMode: "hold" };
    expect(hotkeyInfo(null).commandEnabled).toBe(true);
    expect(hotkeyInfo({ ...base, hotkeyShortcutsLegend: [{ id: "memo", action: "Memo", prefix: null, keys: ["fn", "⌃ Control"] }] }).commandEnabled).toBe(false);
    expect(hotkeyInfo({ ...base, hotkeyShortcutsLegend: [{ id: "command", action: "Command", prefix: null, keys: ["fn", "⇧ Shift"] }] }).commandEnabled).toBe(true);
  });

  it("draws the trigger like the chords and knows when it's fn", () => {
    const fn = hotkeyInfo({ hotkeyTrigger: "fn", hotkeyTriggerLabel: "FN / Globe", hotkeyMode: "hold", hotkeyShortcutsLegend: [{ id: "dictate", action: "Dictate", prefix: "Hold", keys: ["FN"] }] });
    expect(fn.triggerKey).toBe("FN");
    expect(fn.isFn).toBe(true);
    const opt = hotkeyInfo({ hotkeyTrigger: "rightOption", hotkeyTriggerLabel: "⌥R", hotkeyMode: "hold", hotkeyShortcutsLegend: [] });
    expect(opt.triggerKey).toBe("⌥R");
    expect(opt.isFn).toBe(false);
  });
});

describe("Insights week chart", () => {
  const day = (speakingSeconds: number, i: number) => ({ day: `d${i}`, label: `D${i}`, speakingSeconds, words: 0, dictations: 0, meetings: 0 });

  it("scales bars to the busiest day and labels only today and the peak", () => {
    const w = weekChart([100, 0, 400, 200].map(day));
    expect(w.heights).toEqual([25, 0, 100, 50]);
    expect([...w.labelled].sort()).toEqual([2, 3]);
    expect(w.peak).toBe(2);
    expect(w.average).toBeCloseTo((100 + 400 + 200) / 3);
  });

  it("keeps small days visible and skips the average with one active day", () => {
    const w = weekChart([1, 0, 0, 1000].map(day));
    expect(w.heights[0]).toBe(6);
    expect(weekChart([0, 0, 300].map(day)).average).toBe(0);
  });

  it("handles an empty week", () => {
    const w = weekChart([0, 0, 0].map(day));
    expect(w.heights).toEqual([0, 0, 0]);
    expect(w.labelled.size).toBe(0);
    expect(w.average).toBe(0);
  });
});

describe("home welcome card", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

  it("draws its shortcuts as physical keycaps and leaves voice commands out until they ship", async () => {
    // ?welcome: the mock's young vault with every card showing.
    history.replaceState(null, "", "/?welcome");
    vi.resetModules();
    const { act, createElement } = await import("react");
    const { createRoot } = await import("react-dom/client");
    const { HomeWelcome } = await import("../components/Welcome");
    const host = document.createElement("div");
    document.body.append(host);
    const root = createRoot(host);
    act(() => root.render(createElement(HomeWelcome, { onOpenVault: () => undefined, onOpenSupport: () => undefined })));
    for (let i = 0; i < 4; i++) await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
    const card = host.querySelector('[data-welcome="home"]');
    expect(card).not.toBeNull();
    expect(card!.querySelectorAll(".welcome-shortcuts .keys .key").length).toBeGreaterThanOrEqual(3);
    expect(card!.querySelector(".welcome-kbd")).toBeNull();
    expect(card!.textContent).not.toMatch(/command/i);
    act(() => root.unmount());
    host.remove();
    history.replaceState(null, "", "/");
  });
});

describe("vault welcome card", () => {
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

  it("says we can’t read the vault, not that we don’t", async () => {
    history.replaceState(null, "", "/?welcome");
    vi.resetModules();
    const { act, createElement } = await import("react");
    const { createRoot } = await import("react-dom/client");
    const { VaultWelcome } = await import("../components/Welcome");
    const host = document.createElement("div");
    document.body.append(host);
    const root = createRoot(host);
    act(() => root.render(createElement(VaultWelcome, { onReveal: () => undefined })));
    for (let i = 0; i < 4; i++) await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
    const card = host.querySelector('[data-welcome="vault"]');
    expect(card).not.toBeNull();
    expect(card!.textContent).toContain("We can’t read any of it.");
    expect(card!.textContent).not.toMatch(/don[’']t read/);
    act(() => root.unmount());
    host.remove();
    history.replaceState(null, "", "/");
  });
});
