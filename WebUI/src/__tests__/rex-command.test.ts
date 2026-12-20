// @vitest-environment jsdom
import { afterEach, describe, expect, it } from "vitest";
import { rexCommand } from "../components/MCPModal";

describe("rexCommand", () => {
  afterEach(() => document.documentElement.classList.remove("platform-win"));

  it("keeps the Mac command", () => {
    expect(rexCommand("claude", "/Users/example/ b/mcp.sh")).toBe('claude mcp add -s user resonant -- "/Users/example/ b/mcp.sh"');
    expect(rexCommand("codex", null)).toBe("");
  });

  it("starts the MCP server, not the app, on Windows", () => {
    document.documentElement.classList.add("platform-win");
    expect(rexCommand("codex", "C:\\Program Files\\Resonant\\resonant.exe"))
      .toBe('codex mcp add resonant "--" "C:\\Program Files\\Resonant\\resonant.exe" --mcp');
  });
});
