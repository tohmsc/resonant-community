import { describe, expect, it } from "vitest";
import { BRIDGE_METHODS } from "../bridge";
import { mock } from "../mockBridge";

describe("Free offline local backup & zero-login support bridge methods", () => {
  it("exposes local backup export/import and support methods in BRIDGE_METHODS", () => {
    for (const method of [
      "backup.exportLocal",
      "backup.importLocal",
      "vault.reveal",
      "support.submit",
    ] as const) {
      expect(BRIDGE_METHODS).toContain(method);
    }
  });

  it("mock bridge handles local backup export/import and zero-login support submission", async () => {
    const exported = (await mock("backup.exportLocal", undefined)) as {
      ok: boolean;
      entryCount: number;
      path: string | null;
    };
    expect(exported.ok).toBe(true);
    expect(exported.entryCount).toBeGreaterThan(0);
    expect(exported.path).toContain(".resonantbackup");

    const imported = (await mock("backup.importLocal", undefined)) as {
      ok: boolean;
      entryCount: number;
    };
    expect(imported.ok).toBe(true);
    expect(imported.entryCount).toBeGreaterThan(0);

    const supportRes = (await mock("support.submit", {
      kind: "bug",
      email: "user@example.com",
      message: "Hotkey did not trigger",
      includeDiagnostics: true,
    })) as { ok: boolean; ticketId: string; t3Dispatched: boolean; diagnosticsAttached?: boolean };
    expect(supportRes.ok).toBe(true);
    expect(supportRes.ticketId).toMatch(/^sup_/);
    expect(supportRes.t3Dispatched).toBe(true);
    expect(supportRes.diagnosticsAttached).toBe(true);
  });
});
