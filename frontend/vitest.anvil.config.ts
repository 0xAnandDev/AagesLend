import { defineConfig } from "vitest/config";

/** Protocol e2e suite against a live Anvil chain (see src/e2e/protocol.anvil.ts). Not part of `npm test`. */
export default defineConfig({
  test: {
    environment: "node",
    include: ["src/e2e/**/*.anvil.ts"],
    testTimeout: 120_000,
    hookTimeout: 120_000,
    fileParallelism: false,
    sequence: { concurrent: false },
  },
});
