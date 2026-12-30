import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

// Owner console v2 sample renders (static HTML for design review and screenshots).
// ADMIN_V2_SCREENS_OUT=<dir> npx vitest run --config vitest.admin-v2-screens.config.ts
export default defineConfig({
  resolve: {
    alias: {
      "@": fileURLToPath(new URL("./src", import.meta.url)),
    },
  },
  test: {
    environment: "node",
    include: ["test/admin-v2-screens/*.test.tsx"],
  },
});
