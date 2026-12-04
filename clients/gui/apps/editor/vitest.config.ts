import { defineConfig, mergeConfig } from "vitest/config";
import app from "./vite.config.ts";

// The editor's tests run on its own Vite configuration, in jsdom for a page, and speak to it
// as its host does: messages posted to the window, answers read from what it posts back.
export default mergeConfig(
  app,
  defineConfig({
    test: {
      environment: "jsdom",
      include: ["test/**/*.test.ts"],
      testTimeout: 30_000,
      // Shuffled at full parallelism by `pnpm test:load`, as the apps' are.
    },
  }),
);
