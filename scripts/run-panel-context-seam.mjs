#!/usr/bin/env node
/**
 * Panel-context byte seam (spec/bot-api/v1.7). See docs/operations/bot-api-panel-context.md.
 *
 *   node scripts/run-panel-context-seam.mjs
 *     Platform only: both contract packs, then real bot host -> Shell -> local PG17 -> webhook
 *     bytes for the four listed apps. Needs `pnpm db:start`; rolls every transaction back.
 *
 *   PANEL_SEAM_DIR=<empty dir> node scripts/run-panel-context-seam.mjs --assembled \
 *     --desktop <root> --sdk <root> --tarballs <dir> --taylor <root> --nobitax <root> --andy <root> --moon <root>
 *     Passes one set of captured bytes through every repository's own tests. A stage counts only
 *     when it leaves a receipt naming the exact bytes it read, so a skipped test cannot pass.
 *
 * Payloads are never printed: failures name a stage.
 */
import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { resolveSeamSupabaseTarget } from "./run-app-manage-wire-seam.mjs";

const repositoryRoot = fileURLToPath(new URL("..", import.meta.url));
const PACKS = ["spec/bot-api/v1.6", "spec/bot-api/v1.7"];
export const APPS = ["andy", "taylor", "moon", "nobitax"];
const COMMON_STAGES = ["catalog", "admitted", "host-body", "sql-draft", "webhook-context", "posted-bytes", "body-digest",
  "public-update", "accepted", "private-chat", "reply-scrub", "other-person", "disabled-request", "disabled", "rolled-back"];
const FIXTURE_STAGES = ["host-fixture", "sql-fixture", "webhook-fixture"];
export const EXPECTED_STAGES = APPS.flatMap(app =>
  [...COMMON_STAGES, ...(["andy", "taylor"].includes(app) ? FIXTURE_STAGES : [])].map(stage => `${app}:${stage}`)).sort();

const FLAGS = ["desktop", "sdk", "tarballs", "taylor", "nobitax", "andy", "moon"];
/** The one focused test per repository (plan section 6.4). Each runs in its checkout with PANEL_SEAM_* set. */
export const STAGES = [
  { name: "sdk-guest", flag: "sdk", reads: [], writes: "guest.context.json",
    command: ["npx", "--no-install", "vitest", "run", "packages/atum/test/panel-context.test.ts"] },
  { name: "desktop", flag: "desktop", directory: "apps/desktop", reads: ["guest.context.json"], writes: "matrix.event.json",
    command: ["npx", "--no-install", "vitest", "run", "electron/app-view/controller.test.ts", "src/matrix/panel-context.test.ts"] },
  { name: "platform" },
  { name: "sdk-reader", flag: "sdk", reads: ["webhook.update.json"],
    command: ["npx", "--no-install", "vitest", "run", "packages/atum/test/panel-context.test.ts"] },
  { name: "taylor", flag: "taylor", directory: "research", app: true, command: ["node", "--test", "panel-context.test.mjs"] },
  { name: "nobitax", flag: "nobitax", app: true, command: ["npx", "--no-install", "vitest", "run", "tests/atum-panel-context.test.ts"] },
  { name: "andy", flag: "andy", app: true,
    command: ["node", "--import", "tsx", "--import", "./tests/setup/server-only-loader.mjs", "--test", "tests/atum-panel-context.test.ts"] },
  { name: "moon", flag: "moon", app: true, command: ["npx", "--no-install", "vitest", "run", "tests/unit/atum-panel-context.test.ts"] },
];

const sha256 = path => createHash("sha256").update(readFileSync(path)).digest("hex");
const isDirectory = path => existsSync(path) && statSync(path).isDirectory();

/** Everything is checked before the first stage runs. */
export function parseArguments(argv, env = process.env) {
  if (argv.length === 0) {
    if (env.PANEL_SEAM_DIR) throw new Error("panel_seam_dir_requires_assembled");
    return { assembled: false };
  }
  if (argv[0] !== "--assembled") throw new Error("panel_context_seam_arguments_invalid");
  const paths = {};
  for (let index = 1; index < argv.length; index += 2) {
    const flag = argv[index]?.replace(/^--/u, "");
    if (!FLAGS.includes(flag) || argv[index] !== `--${flag}` || Object.hasOwn(paths, flag)) throw new Error("panel_context_seam_arguments_invalid");
    const value = argv[index + 1];
    if (!value || !isAbsolute(value) || !isDirectory(value)) throw new Error(`panel_context_seam_path_invalid:${flag}`);
    paths[flag] = value;
  }
  const missing = FLAGS.filter(flag => !Object.hasOwn(paths, flag));
  if (missing.length) throw new Error(`panel_context_seam_path_missing:${missing.join(",")}`);
  const directory = env.PANEL_SEAM_DIR;
  if (!directory || !isAbsolute(directory) || !isDirectory(directory)) throw new Error("panel_seam_dir_invalid");
  if (readdirSync(directory).length) throw new Error("panel_seam_dir_not_empty");
  return { assembled: true, paths, directory };
}

/** The packed release every app installs, by its own checksum list. */
export function verifyTarballs(directory) {
  const sums = join(directory, "SHA256SUMS");
  if (!existsSync(sums)) throw new Error("panel_context_seam_tarballs_unverified");
  const listed = readFileSync(sums, "utf8").trim().split("\n").map(line => /^([0-9a-f]{64}) [ *]([A-Za-z0-9@._-]+\.tgz)$/u.exec(line));
  if (listed.some(entry => entry === null)) throw new Error("panel_context_seam_tarballs_unverified");
  const names = listed.map(entry => entry[2]).sort();
  const present = readdirSync(directory).filter(name => name.endsWith(".tgz")).sort();
  if (!names.some(name => name.includes("atum")) || JSON.stringify(names) !== JSON.stringify(present)
    || listed.some(([, digest, name]) => sha256(join(directory, name)) !== digest)) {
    throw new Error("panel_context_seam_tarballs_unverified");
  }
}

/** A stage proves it ran by recording the SHA-256 of each file it read. */
export function verifyReceipt(directory, stage, reads) {
  const path = join(directory, "receipts", `${stage}.json`);
  let receipt;
  try { receipt = JSON.parse(readFileSync(path, "utf8")); } catch { throw new Error(`panel_context_seam_stage_skipped:${stage}`); }
  const wanted = Object.fromEntries(reads.map(name => [name, sha256(join(directory, name))]));
  if (receipt?.stage !== stage || JSON.stringify(Object.entries(receipt.read ?? {}).sort()) !== JSON.stringify(Object.entries(wanted).sort())) {
    throw new Error(`panel_context_seam_bytes_differ:${stage}`);
  }
}

function run(stage, [file, ...args], options) {
  return new Promise((resolveRun, reject) => {
    const child = spawn(file, args, { stdio: "inherit", ...options });
    child.once("error", () => reject(new Error(`panel_context_seam_failed:${stage}`)));
    child.once("exit", code => code === 0 ? resolveRun() : reject(new Error(`panel_context_seam_failed:${stage}`)));
  });
}

async function platform(directory) {
  const { sourceDatabasePort } = resolveSeamSupabaseTarget(process.env);
  const temporary = mkdtempSync(join(tmpdir(), "atum-panel-context-report-"));
  const report = join(temporary, "stages.json");
  const { PANEL_SEAM_DIR: _unused, ...environment } = process.env;
  try {
    await run("platform", ["pnpm", "--filter", "shell", "exec", "vitest", "run", "--config", "vitest.panel-context-seam.config.ts"], {
      cwd: repositoryRoot,
      env: { ...environment, ATUM_PANEL_CONTEXT_SEAM_REPORT: report,
        ATUM_PANEL_CONTEXT_SEAM_DATABASE_URL: `postgresql://postgres:postgres@127.0.0.1:${sourceDatabasePort}/postgres`,
        ...(directory ? { PANEL_SEAM_DIR: directory } : {}) },
    });
    const stages = existsSync(report) ? JSON.parse(readFileSync(report, "utf8")).sort() : [];
    if (JSON.stringify(stages) !== JSON.stringify(EXPECTED_STAGES)) throw new Error("panel_context_seam_stage_skipped:platform");
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
}

async function main() {
  const options = parseArguments(process.argv.slice(2));
  if (options.assembled) verifyTarballs(options.paths.tarballs);
  await run("packs", ["python3", "spec/_tools/contract_pack.py", ...PACKS], { cwd: repositoryRoot });
  await run("packs", ["node", "spec/_tools/contract_pack.mjs", ...PACKS], { cwd: repositoryRoot });
  if (!options.assembled) {
    await platform(null);
    console.log(`PANEL_CONTEXT_SEAM_OK mode=platform stages=${EXPECTED_STAGES.length} skipped=0`);
    return;
  }
  const { directory, paths } = options;
  mkdirSync(join(directory, "receipts"));
  for (const stage of STAGES) {
    if (stage.name === "platform") {
      await platform(directory);
      continue;
    }
    const reads = stage.app ? [`apps/${stage.name}.webhook.json`, `apps/${stage.name}.wrong-owner.webhook.json`] : stage.reads;
    await run(stage.name, stage.command, { cwd: join(paths[stage.flag], stage.directory ?? "."),
      env: { ...process.env, PANEL_SEAM_DIR: directory, PANEL_SEAM_STAGE: stage.name, EXPERT_SDK_RELEASE_DIR: paths.tarballs } });
    verifyReceipt(directory, stage.name, reads);
    if (stage.writes && !existsSync(join(directory, stage.writes))) throw new Error(`panel_context_seam_stage_skipped:${stage.name}`);
  }
  console.log(`PANEL_CONTEXT_SEAM_OK mode=assembled stages=${STAGES.length} skipped=0`);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(error => { console.error(error instanceof Error ? error.message : "panel_context_seam_failed"); process.exitCode = 1; });
}
