import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

export default defineConfig({
  resolve: {
    alias: { "@": fileURLToPath(new URL("./src", import.meta.url)) },
  },
  test: {
    testTimeout: 30_000,
    environment: "node",
    include: ["test/integration/app-manage-wire-seam.test.ts"],
    fileParallelism: false,
    restoreMocks: true,
  },
});
