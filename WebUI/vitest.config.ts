import { defineConfig } from "vitest/config";

// Unit and contract tests for the bridge. jsdom provides `window` and
// `location`, which bridge.ts touches when it loads.
export default defineConfig({
  test: {
    environment: "jsdom",
    include: ["src/__tests__/**/*.test.{ts,tsx}"],
    testTimeout: 15_000,
    hookTimeout: 15_000,
  },
});
