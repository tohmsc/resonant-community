import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { describe, expect, it, vi } from "vitest";
import { CURATED_FOLDER_EMOJIS, FolderEmojiButton, FolderGlyph, nextGridIndex, normalizeFolderEmoji, supportsProjectEmoji } from "../components/FolderEmoji";
import { FolderNameDialog, buildProjectMenuSpec } from "../components/Organize";

describe("project emoji", () => {
  it("keeps one emoji grapheme, including ZWJ sequences, flags, keycaps and variation selectors", () => {
    expect(normalizeFolderEmoji("👨‍💻 dev team")).toBe("👨‍💻");
    expect(normalizeFolderEmoji("🇺🇸")).toBe("🇺🇸");
    expect(normalizeFolderEmoji("1️⃣")).toBe("1️⃣");
    expect(normalizeFolderEmoji("#⃣")).toBe("#⃣");
    expect(normalizeFolderEmoji("⚙️")).toBe("⚙️");
    expect(normalizeFolderEmoji("  🚀  ")).toBe("🚀");
  });

  it("accepts multi-skin-tone ZWJ sequences (35 bytes) under the 40-byte cap", () => {
    const kiss = "\u{1F469}\u{1F3FB}\u200D\u2764\uFE0F\u200D\u{1F48B}\u200D\u{1F468}\u{1F3FF}";
    expect(new TextEncoder().encode(kiss).length).toBe(35);
    expect(normalizeFolderEmoji(kiss)).toBe(kiss);
  });

  it("rejects plain text, digits, symbols, stray modifiers, lone regional indicators and empty values", () => {
    for (const raw of ["♡", "♞", "✎", "a", "1", "#", "Hi🚀", "a️", "️", "a⃣", "1️", "🚀\u20E3", "a\u{1F3FB}", "\u{1F3FB}", "🇺", "", "   ", null, undefined]) {
      expect(normalizeFolderEmoji(raw)).toBeNull();
    }
  });

  it("ships 23 valid presets that fill the 8x3 grid with the default cell", () => {
    expect(CURATED_FOLDER_EMOJIS).toHaveLength(23);
    expect(new Set(CURATED_FOLDER_EMOJIS).size).toBe(23);
    for (const e of CURATED_FOLDER_EMOJIS) expect(normalizeFolderEmoji(e)).toBe(e);
  });
});

describe("emoji grid keyboard navigation", () => {
  it("moves across, wraps and jumps rows in the 8-column grid", () => {
    expect(nextGridIndex("ArrowRight", 0)).toBe(1);
    expect(nextGridIndex("ArrowRight", 23)).toBe(0);
    expect(nextGridIndex("ArrowLeft", 0)).toBe(23);
    expect(nextGridIndex("ArrowDown", 3)).toBe(11);
    expect(nextGridIndex("ArrowDown", 19)).toBe(3);
    expect(nextGridIndex("ArrowUp", 11)).toBe(3);
    expect(nextGridIndex("ArrowUp", 3)).toBe(19);
    expect(nextGridIndex("Home", 14)).toBe(0);
    expect(nextGridIndex("End", 2)).toBe(23);
    expect(nextGridIndex("Enter", 2)).toBeNull();
  });
});

describe("project menu", () => {
  it("uses Title Case for the edit action like its siblings", () => {
    const noop = () => {};
    const spec = buildProjectMenuSpec(
      { id: "p1", name: "Sales", count: 0 },
      { onOpen: noop, onRename: noop, onRules: noop, onDelete: noop },
    );
    const labels = spec.entries.flatMap((entry) => ("label" in entry ? [entry.label] : []));
    expect(labels).toContain("Edit Project…");
    expect(labels).not.toContain("Edit project…");
  });
});

describe("platform support & persistence error handling", () => {
  it("enables custom emoji UI and glyph rendering on Windows", () => {
    Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true });
    expect(supportsProjectEmoji()).toBe(true);
    document.documentElement.classList.add("platform-win");
    try {
      expect(supportsProjectEmoji()).toBe(true);
      const container = document.createElement("div");
      const root = createRoot(container);
      act(() => {
        root.render(createElement(FolderGlyph, { emoji: "🚀" }));
      });
      const glyph = container.querySelector(".fe-glyph");
      expect(glyph).not.toBeNull();
      expect(glyph?.textContent).toBe("🚀");

      act(() => {
        root.render(createElement(FolderNameDialog, {
          open: true,
          onOpenChange: () => {},
          title: "New project",
          initial: "",
          submitLabel: "Create",
          onSubmit: async () => {},
        }));
      });
      expect(document.querySelector('[aria-label="Choose project emoji"]')).not.toBeNull();
      act(() => { root.unmount(); });
    } finally {
      document.documentElement.classList.remove("platform-win");
    }
  });

  it("keeps FolderEmojiButton open when persistence fails and closes once it succeeds", async () => {
    const container = document.createElement("div");
    document.body.appendChild(container);
    const root = createRoot(container);
    const onChange = vi.fn()
      .mockRejectedValueOnce(new Error("Disk full"))
      .mockResolvedValueOnce(undefined);

    act(() => {
      root.render(createElement(FolderEmojiButton, {
        value: "💼",
        onChange,
        label: "Change icon",
      }));
    });

    const trigger = container.querySelector("button");
    expect(trigger).not.toBeNull();
    await act(async () => {
      trigger?.click();
    });
    expect(document.querySelector(".fe-pop")).not.toBeNull();

    const rocket = Array.from(document.querySelectorAll(".fe-opt")).find((b) => b.textContent === "🚀");
    expect(rocket).toBeDefined();
    await act(async () => {
      rocket?.dispatchEvent(new MouseEvent("click", { bubbles: true }));
    });
    expect(onChange).toHaveBeenCalledWith("🚀");
    expect(document.querySelector(".fe-pop")).not.toBeNull();

    await act(async () => {
      rocket?.dispatchEvent(new MouseEvent("click", { bubbles: true }));
    });
    expect(document.querySelector(".fe-pop")).toBeNull();

    act(() => { root.unmount(); });
    container.remove();
  });
});
