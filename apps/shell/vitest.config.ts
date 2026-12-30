import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

export default defineConfig({
  resolve: {
    alias: {
      "@": fileURLToPath(new URL("./src", import.meta.url)),
    },
  },
  test: {
    environment: "jsdom",
    include: [
      "src/**/*.test.tsx",
      "src/middleware.test.ts",
      "src/instrumentation-node.connect.test.ts",
      "src/middleware.*.test.ts",
      "src/**/route.test.ts",
      "src/app/api/desktop/v1/_lib/*.test.ts",
      "src/lib/{actions,claims}/*.test.ts",
      "src/lib/bot-api/*.test.ts",
      "src/lib/__tests__/*.test.ts",
      "src/lib/look-packs/*.test.ts",
      "src/lib/app-submissions/*.test.ts",
      "src/lib/specialists/__tests__/*.test.ts",
      "src/lib/supabase/*.test.ts",
    ],
    restoreMocks: true,
    testTimeout: 60_000,
  },
});
