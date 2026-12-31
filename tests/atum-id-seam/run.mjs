#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { loadMoonModules } from "./lib/moon-loader.mjs";
import { parseCliArgs, verifyProvenance } from "./lib/provenance.mjs";
import { createSeamStack } from "./lib/seam-stack.mjs";
import { runAllScenarios } from "./scenarios.mjs";

const __dirname = dirname(fileURLToPath(import.meta.url));
const platformRoot = resolve(__dirname, "../..");

async function main() {
  const startedAt = new Date().toISOString();
  const t0 = Date.now();

  const { moonRepo, moonSha, jsonOut } = parseCliArgs(process.argv.slice(2));
  const provenance = verifyProvenance({ platformRoot, moonRepo, moonSha });
  // Never run stale ignored JS from a different checkout.
  for (const pkg of ["@atum/protocol", "@atum/atum-id"]) {
    execFileSync("pnpm", ["--filter", pkg, "build"], { cwd: platformRoot, stdio: "pipe" });
  }
  if (jsonOut) {
    let parent = jsonOut;
    while (!existsSync(parent)) parent = dirname(parent);
    const target = realpathSync(parent);
    const root = realpathSync(moonRepo);
    if (target === root || target.startsWith(root + "/")) throw new Error("PROVENANCE_FAILED: output inside Moon");
  }
  const moon = await loadMoonModules(moonRepo);

  const stack = await createSeamStack({
    platformRoot,
    moonRepo,
    pg17: provenance.pg17,
    moon,
  });

  let results;
  try {
    results = await runAllScenarios(stack);
  } finally {
    await stack.closeAll();
  }

  const passed = results.filter((r) => r.status === "passed").length;
  const failed = results.filter((r) => r.status === "failed").length;
  const skipped = 16 - passed - failed;
  const totalAssertions = results.reduce((sum, r) => sum + r.assertions, 0);

  // Strictly redacted machine-readable report (ZERO raw tokens, cookies, secrets, or PII)
  const report = {
    schema: "atum.id.seam-proof/1",
    startedAt,
    completedAt: new Date().toISOString(),
    durationMs: Date.now() - t0,
    platformSha: provenance.platformSha,
    harnessTree: provenance.harnessTree,
    moonSha: provenance.moonSha,
    specManifestSha256: provenance.specManifestSha256,
    specFileDigests: provenance.specFileDigests,
    nodeVersion: provenance.nodeVersion,
    pg17Version: provenance.pg17Version,
    platformMigrationsApplied: stack.platformPg.migrationsApplied,
    moonMigrationsApplied: stack.moonPg.migrationsApplied,
    summary: {
      total: results.length,
      passed,
      failed,
      skipped,
      totalAssertions,
      verdict: passed === 16 && failed === 0 && skipped === 0 ? "PASS" : "FAIL",
    },
    cases: results.map(({ id, title, status, assertions, durationMs, error }) => ({
      id,
      title,
      status,
      assertions,
      durationMs,
      ...(error ? { error } : {}),
    })),
  };

  if (jsonOut) {
    mkdirSync(dirname(jsonOut), { recursive: true });
    writeFileSync(jsonOut, JSON.stringify(report, null, 2) + "\n", "utf8");
  }

  // Concise structured stdout report
  console.log("=== Atum ID Cross-Repository Seam Proof (Phase 2 WS-X: P2-1..P2-16) ===");
  console.log(`Platform SHA : ${report.platformSha}`);
  console.log(`Moon SHA     : ${report.moonSha}`);
  console.log(`Spec Pin SHA : ${report.specManifestSha256}`);
  console.log(`Node / PG17  : ${report.nodeVersion} / ${report.pg17Version}`);
  console.log(
    `Migrations   : Platform=${report.platformMigrationsApplied}, Moon=${report.moonMigrationsApplied}`,
  );
  console.log("");
  for (const c of report.cases) {
    const tag = c.status === "passed" ? "PASS" : "FAIL";
    const errSuffix = c.error ? ` -- ${c.error}` : "";
    console.log(
      `  [${tag}] ${c.id.padEnd(5)} (${String(c.assertions).padStart(2)} assertions, ${String(c.durationMs).padStart(4)}ms) ${c.title}${errSuffix}`,
    );
  }
  console.log("");
  console.log(
    `VERDICT: ${report.summary.verdict} (${passed}/16 passed, ${failed} failed, ${skipped} skipped, ${totalAssertions} total assertions, ${report.durationMs}ms)`,
  );

  if (report.summary.verdict !== "PASS") {
    process.exitCode = 1;
  }
}

process.once("SIGINT", () => process.exit(130));
process.once("SIGTERM", () => process.exit(143));
main().catch((err) => {
  // Errors from assertions, SQL, TLS and child processes may include private bytes.
  console.error(err?.message?.startsWith("PROVENANCE_FAILED:")
    ? "PROVENANCE_FAILED: check clean checkouts, pin, fixtures and prerequisites"
    : "SEAM_FAILED: setup, execution or teardown failed", err?.stack?.match(/(?:run|provenance|pg-clusters|seam-stack)\.mjs:\d+/)?.[0] ?? "");
  process.exitCode = 1;
});
