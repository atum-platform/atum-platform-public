import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { EXPECTED_STAGES, STAGES, parseArguments, verifyReceipt, verifyTarballs } from "./run-panel-context-seam.mjs";

const digest = value => createHash("sha256").update(value).digest("hex");
function scratch(t) {
  const root = mkdtempSync(join(tmpdir(), "atum-panel-context-runner-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return root;
}
const FLAGS = ["desktop", "sdk", "tarballs", "taylor", "nobitax", "andy", "moon"];

test("platform mode takes no argument and ignores no artifact directory", () => {
  assert.deepEqual(parseArguments([], {}), { assembled: false });
  assert.throws(() => parseArguments([], { PANEL_SEAM_DIR: "/x" }), /requires_assembled/u);
  assert.throws(() => parseArguments(["--desktop", "/x"], {}), /arguments_invalid/u);
});

test("assembled mode needs every checkout and an empty artifact directory before anything runs", t => {
  const root = scratch(t);
  const paths = Object.fromEntries(FLAGS.map(flag => [flag, join(root, flag)]));
  for (const path of Object.values(paths)) mkdirSync(path);
  const directory = join(root, "seam"); mkdirSync(directory);
  const argv = without => ["--assembled", ...FLAGS.filter(flag => flag !== without).flatMap(flag => [`--${flag}`, paths[flag]])];
  assert.deepEqual(parseArguments(argv(), { PANEL_SEAM_DIR: directory }), { assembled: true, paths, directory });
  for (const flag of FLAGS) assert.throws(() => parseArguments(argv(flag), { PANEL_SEAM_DIR: directory }), new RegExp(`path_missing:${flag}$`, "u"));
  assert.throws(() => parseArguments([...argv("moon"), "--moon", join(root, "absent")], { PANEL_SEAM_DIR: directory }), /path_invalid:moon/u);
  assert.throws(() => parseArguments([...argv("moon"), "--moon", "relative"], { PANEL_SEAM_DIR: directory }), /path_invalid:moon/u);
  assert.throws(() => parseArguments([...argv(), "--moon", paths.moon], { PANEL_SEAM_DIR: directory }), /arguments_invalid/u);
  assert.throws(() => parseArguments([...argv(), "--skinexa", paths.moon], { PANEL_SEAM_DIR: directory }), /arguments_invalid/u);
  assert.throws(() => parseArguments(argv(), {}), /panel_seam_dir_invalid/u);
  writeFileSync(join(directory, "webhook.update.json"), "{}");
  assert.throws(() => parseArguments(argv(), { PANEL_SEAM_DIR: directory }), /panel_seam_dir_not_empty/u);
});

test("the packed release must match its own checksum list exactly", t => {
  const root = scratch(t);
  assert.throws(() => verifyTarballs(root), /tarballs_unverified/u);
  writeFileSync(join(root, "expert-atum-0.5.0.tgz"), "bytes");
  writeFileSync(join(root, "SHA256SUMS"), `${digest("bytes")}  expert-atum-0.5.0.tgz\n`);
  verifyTarballs(root);
  writeFileSync(join(root, "extra.tgz"), "x");
  assert.throws(() => verifyTarballs(root), /tarballs_unverified/u);
  rmSync(join(root, "extra.tgz"));
  writeFileSync(join(root, "expert-atum-0.5.0.tgz"), "changed");
  assert.throws(() => verifyTarballs(root), /tarballs_unverified/u);
});

test("a stage without a receipt, or with other bytes, fails", t => {
  const root = scratch(t);
  mkdirSync(join(root, "receipts"));
  writeFileSync(join(root, "webhook.update.json"), "bytes");
  const receipt = value => writeFileSync(join(root, "receipts", "sdk-reader.json"), JSON.stringify(value));
  const verify = () => verifyReceipt(root, "sdk-reader", ["webhook.update.json"]);
  assert.throws(verify, /stage_skipped:sdk-reader/u);
  receipt({ stage: "sdk-reader", read: {} });
  assert.throws(verify, /bytes_differ:sdk-reader/u);
  receipt({ stage: "sdk-reader", read: { "webhook.update.json": digest("other") } });
  assert.throws(verify, /bytes_differ:sdk-reader/u);
  receipt({ stage: "sdk-reader", read: { "webhook.update.json": digest("bytes") } });
  verify();
});

test("every app has its own stage and the platform list has no duplicates", () => {
  assert.deepEqual(STAGES.filter(stage => stage.app).map(stage => stage.name).sort(), ["andy", "moon", "nobitax", "taylor"]);
  assert.equal(new Set(EXPECTED_STAGES).size, EXPECTED_STAGES.length);
});
