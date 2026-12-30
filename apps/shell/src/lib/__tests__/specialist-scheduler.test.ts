// @vitest-environment node
import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

// One authoritative scheduler for the durable specialist queue: the database's pg_cron job
// `atum-specialist-turns` (migration 0013, every minute, through pg_net and Vault). The Vercel cron
// that used to call the same route every five minutes was a duplicate trigger (COST-DUP-SCHEDULE).
describe("specialist turn scheduling", () => {
  it("is not also scheduled by Vercel cron", () => {
    const config = JSON.parse(readFileSync(new URL("../../../vercel.json", import.meta.url), "utf8")) as {
      crons: { path: string }[];
    };
    expect(config.crons.map((cron) => cron.path)).not.toContain("/api/cron/specialist-turns");
    expect(config.crons.map((cron) => cron.path)).not.toContain("/api/cron/company-private-cos-erasure");
  });

  it("keeps every other Vercel cron path unique", () => {
    const config = JSON.parse(readFileSync(new URL("../../../vercel.json", import.meta.url), "utf8")) as {
      crons: { path: string }[];
    };
    const paths = config.crons.map((cron) => cron.path);
    expect(new Set(paths).size).toBe(paths.length);
  });
});
