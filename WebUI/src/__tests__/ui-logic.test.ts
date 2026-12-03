import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { FILTER_SETTINGS, Row } from "../App";
import { commandBot, resolveCommandTarget } from "../commands";
import { hotkeyInfo, shortKey } from "../hotkeys";
import { dictationStatusCopy, displayLevel, normalizeNativeLevel } from "../components/DictationStatus";
import { ringLevel } from "../components/Mark";
import { COMMANDS_HIDDEN, dictationShortcutRows, dictationTabFor, isSettingsPage, SETTINGS_PAGES, showsSpacebarLockToggle, sidebarPageFor } from "../screens/Settings";
import type { FeedItem, FullSettings } from "../bridge";

// UI logic behind the redesign: hotkey copy, the listening rings, command
// feed rows, and the Settings information architecture.

type HotkeyFields = Pick<FullSettings, "hotkeyTrigger" | "hotkeyTriggerLabel" | "hotkeyMode" | "hotkeyShortcutsLegend">;
const settings = (over: Partial<HotkeyFields> = {}): HotkeyFields => ({
  hotkeyTrigger: "fn",
  hotkeyTriggerLabel: "fn (Globe)",
  hotkeyMode: "hold",
  hotkeyShortcutsLegend: [],
  ...over,
});

describe("hotkeyInfo", () => {
  it("shows the key cap, not its description", () => {
    expect(shortKey("fn (Globe)")).toBe("fn");
    expect(hotkeyInfo(settings()).trigger).toBe("fn");
  });

  it("uses the user's real trigger for command and memo chords", () => {
    const info = hotkeyInfo(settings({ hotkeyTrigger: "rightOption", hotkeyTriggerLabel: "⌥R" }));
    expect(info.trigger).toBe("⌥R");
    expect(info.commandKeys).toEqual(["⌥R", "⇧ Shift"]);
    expect(info.memoKeys).toEqual(["⌥R", "⌃ Control"]);
  });

  it("prefers Swift's shortcut legend when present", () => {
    const info = hotkeyInfo(settings({ hotkeyShortcutsLegend: [{ id: "command", action: "Command", prefix: null, keys: ["F5", "⇧ Shift"] }] }));
    expect(info.commandKeys).toEqual(["F5", "⇧ Shift"]);
  });

  it("says Tap in toggle mode and falls back to fn without settings", () => {
    expect(hotkeyInfo(settings({ hotkeyMode: "toggle" })).verb).toBe("Tap");
    expect(hotkeyInfo(null)).toMatchObject({ trigger: "fn", verb: "Hold" });
  });
});

describe("listening rings", () => {
  it("stays dark for room noise and lights up for conversational speech", () => {
    expect(displayLevel(0.005)).toBe(0);
    // Quiet speech already reaches the first ring.
    expect(ringLevel(displayLevel(0.04), 1, 3)).toBeGreaterThan(0.3);
    // Normal speech reaches the outer ring without clipping.
    expect(ringLevel(displayLevel(0.15), 2, 3)).toBeGreaterThan(0.2);
    expect(ringLevel(displayLevel(0.35), 2, 3)).toBe(1);
  });

  it("is monotonic and clamped", () => {
    let prev = -1;
    for (let x = 0; x <= 1.2; x += 0.05) {
      const v = displayLevel(x);
      expect(v).toBeGreaterThanOrEqual(prev);
      expect(v).toBeLessThanOrEqual(1);
      prev = v;
    }
    expect(ringLevel(2, 3, 4)).toBe(1);
    expect(ringLevel(-1, 1, 4)).toBe(0);
  });

  it("rescales native perceptual levels without saturating on quiet room noise", () => {
    expect(normalizeNativeLevel(0)).toBe(0);
    expect(normalizeNativeLevel(0.28)).toBe(0);
    expect(normalizeNativeLevel(0.41)).toBeLessThan(0.2);
    const speech = normalizeNativeLevel(0.76);
    expect(speech).toBeGreaterThan(0.6);
    expect(speech).toBeLessThan(0.8);
    expect(normalizeNativeLevel(1.2)).toBe(1);
  });
});

describe("command feed rows", () => {
  it("reads the bot from bundleId, falling back to the app name", () => {
    expect(commandBot({ bundleId: "openclaw", appName: "OpenClaw" })).toEqual({ id: "openclaw", name: "OpenClaw" });
    expect(commandBot({ bundleId: null, appName: "Claude Desktop" })).toEqual({ id: "claude-desktop", name: "Claude Desktop" });
    expect(commandBot({ bundleId: null, appName: null })).toEqual({ id: "claude-code", name: "Claude Code" });
  });

  it("Run again keeps the original bot even when a folder rule would pick another", () => {
    const bot = commandBot({ bundleId: "cursor", appName: "Cursor" });
    const target = resolveCommandTarget({
      folder: "~/Code/resonant",
      bindings: [{ id: "b", folderPath: "~/Code/resonant", botId: "claude-code" }],
      defaultBotId: "codex",
      explicitBotId: bot.id,
    });
    expect(target.botId).toBe("cursor");
    expect(target.reason).toBe("explicit");
  });
});

describe("Settings information architecture", () => {
  it("lists Speech Models and Commands, and hides Writing, Vocabulary and Diagnostics from the sidebar", () => {
    const visible = SETTINGS_PAGES.filter((p) => !p.hidden).map((p) => p.id);
    expect(visible).toContain("speech-models");
    expect(visible).toContain("commands");
    expect(visible).not.toContain("writing");
    expect(visible).not.toContain("vocabulary");
    expect(visible).not.toContain("diagnostics");
    expect(visible.indexOf("speech-models")).toBe(visible.indexOf("dictation") + 1);
  });

  it("keeps deep routes working by opening Dictation on the right tab", () => {
    for (const p of ["writing", "vocabulary", "diagnostics", "speech-models", "commands"]) expect(isSettingsPage(p)).toBe(true);
    expect(dictationTabFor("writing")).toBe("writing");
    expect(dictationTabFor("vocabulary")).toBe("vocabulary");
    expect(dictationTabFor("dictation")).toBe("general");
    expect(dictationTabFor("meetings")).toBeNull();
    expect(sidebarPageFor("vocabulary")).toBe("dictation");
    expect(sidebarPageFor("diagnostics")).toBe("account");
    expect(sidebarPageFor("commands")).toBe("commands");
    expect(Object.keys(FILTER_SETTINGS).sort()).toEqual(["command", "dictation", "meeting", "memo"]);
  });

  it("exposes Voice Commands in shortcuts and Feed, while honoring explicit commandsHidden=true", () => {
    expect(COMMANDS_HIDDEN).toBe(false);

    const shortcuts = dictationShortcutRows({
      hotkeyTrigger: "fn",
      hotkeyTriggerLabel: "fn (Globe)",
      hotkeyMode: "hold",
      hotkeyHoldLockEnabled: true,
      hotkeyDoubleTapLockEnabled: false,
      aiCommandsEnabled: true,
      commandShortcutEnabled: true,
      hotkeyShortcutsLegend: [],
      hotkeyAlternateTriggers: [],
    });
    expect(shortcuts.some((r) => r.id === "command")).toBe(true);
    expect(shortcuts.some((r) => r.id === "memo")).toBe(true);
    expect(shortcuts.some((r) => r.id === "memo-lock")).toBe(true);

    const hiddenShortcuts = dictationShortcutRows(
      {
        hotkeyTrigger: "fn",
        hotkeyTriggerLabel: "fn (Globe)",
        hotkeyMode: "hold",
        hotkeyHoldLockEnabled: true,
        hotkeyDoubleTapLockEnabled: false,
        aiCommandsEnabled: true,
        commandShortcutEnabled: true,
        hotkeyShortcutsLegend: [],
        hotkeyAlternateTriggers: [],
      },
      { commandsHidden: true },
    );
    expect(hiddenShortcuts.some((r) => r.id === "command")).toBe(false);

    for (const hotkeyTrigger of ["custom:59", "custom:62"] as const) {
      const primaryControlShortcuts = dictationShortcutRows({
        hotkeyTrigger,
        hotkeyTriggerLabel: hotkeyTrigger === "custom:59" ? "Left Control" : "Right Control",
        hotkeyMode: "hold",
        hotkeyHoldLockEnabled: true,
        hotkeyDoubleTapLockEnabled: false,
        aiCommandsEnabled: false,
        commandShortcutEnabled: false,
        hotkeyShortcutsLegend: [],
        hotkeyAlternateTriggers: [],
      });
      expect(primaryControlShortcuts.some((r) => r.id === "memo")).toBe(false);
      expect(primaryControlShortcuts.some((r) => r.id === "memo-lock")).toBe(false);
    }

    const altControlShortcuts = dictationShortcutRows({
      hotkeyTrigger: "fn",
      hotkeyTriggerLabel: "fn (Globe)",
      hotkeyMode: "hold",
      hotkeyHoldLockEnabled: true,
      hotkeyDoubleTapLockEnabled: false,
      aiCommandsEnabled: false,
      commandShortcutEnabled: false,
      hotkeyShortcutsLegend: [],
      hotkeyAlternateTriggers: ["custom:59"],
    });
    expect(altControlShortcuts.some((r) => r.id === "memo")).toBe(false);
    expect(altControlShortcuts.some((r) => r.id === "memo-lock")).toBe(false);

    expect(showsSpacebarLockToggle({
      hotkeyTrigger: "custom:59",
      hotkeyTriggerLabel: "Left Control",
      hotkeyMode: "hold",
      hotkeyShortcutsLegend: [],
      hotkeyAlternateTriggers: [],
    })).toBe(true);
    expect(showsSpacebarLockToggle({
      hotkeyTrigger: "fn",
      hotkeyTriggerLabel: "fn (Globe)",
      hotkeyMode: "hold",
      hotkeyShortcutsLegend: [],
      hotkeyAlternateTriggers: ["custom:59"],
    })).toBe(true);
    expect(showsSpacebarLockToggle({
      hotkeyTrigger: "fn",
      hotkeyTriggerLabel: "fn (Globe)",
      hotkeyMode: "toggle",
      hotkeyShortcutsLegend: [],
      hotkeyAlternateTriggers: [],
    })).toBe(true);
    for (const hotkeyTrigger of ["custom:59", "custom:62"] as const) {
      expect(showsSpacebarLockToggle({
        hotkeyTrigger,
        hotkeyTriggerLabel: hotkeyTrigger === "custom:59" ? "Left Control" : "Right Control",
        hotkeyMode: "toggle",
        hotkeyShortcutsLegend: [],
        hotkeyAlternateTriggers: [],
      })).toBe(false);
    }
    expect(showsSpacebarLockToggle({
      hotkeyTrigger: "fn",
      hotkeyTriggerLabel: "fn (Globe)",
      hotkeyMode: "toggle",
      hotkeyShortcutsLegend: [],
      hotkeyAlternateTriggers: ["custom:59"],
    })).toBe(false);

    const info = hotkeyInfo(settings());
    expect(info.commandEnabled).toBe(true);
    const infoDisabled = hotkeyInfo({ ...settings(), aiCommandsEnabled: false });
    expect(infoDisabled.commandEnabled).toBe(false);

    const idleVisible = dictationStatusCopy({ hearing: false, activeSource: null, sourceLabel: null, micName: "Built-in Mic", hotkey: info });
    expect(idleVisible.detail).toContain("voice command");
    const idleDisabled = dictationStatusCopy({ hearing: false, activeSource: null, sourceLabel: null, micName: "Built-in Mic", hotkey: infoDisabled });
    expect(idleDisabled.detail).toBeNull();
    expect(idleDisabled.tipText).not.toContain("voice command");
    const idleHidden = dictationStatusCopy({ hearing: false, activeSource: null, sourceLabel: null, micName: "Built-in Mic", hotkey: info, commandsHidden: true });
    expect(idleHidden.detail).toBeNull();
    expect(idleHidden.tipText).not.toContain("voice command");

    const activeCommand = dictationStatusCopy({
      hearing: true,
      activeSource: "command",
      sourceLabel: "Command",
      micName: "Built-in Mic",
      hotkey: info,
    });
    expect(activeCommand.headline).toBe("Listening for a command");
    expect(activeCommand.detail).toBe("Let go to send it to your AI agent");

    const savedCommand: FeedItem = {
      id: "cmd-1",
      kind: "command",
      title: "",
      text: "Refactor the tests",
      date: "2026-12-01T10:00:00Z",
      appName: "Claude Code",
      bundleId: "claude-code",
      url: null,
      durationSeconds: 3,
      wordCount: 3,
      folderPath: "~/Code/parakeet-swift",
    };
    const html = renderToStaticMarkup(createElement(Row, {
      it: savedCommand,
      open: true,
      onToggle: () => {},
      folders: [],
      companies: [],
      allTags: [],
      onOpenScope: () => {},
      onNewFolder: () => {},
      onEditTags: () => {},
      onDelete: () => {},
      onAutoTagged: () => {},
    }));
    expect(html).toContain("Refactor the tests");
    expect(html).toContain("Claude Code");
    expect(html).toContain("Run again");
  });
});
