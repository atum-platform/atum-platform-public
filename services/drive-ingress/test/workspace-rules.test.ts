import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { commitResult, decidePlacement, excluded, siblingPath, validPath, WorkspaceError, wsError, WS_REASONS } from "../src/workspace-rules.ts";

const pack = new URL("../../../spec/workspace-transactions/v1/", import.meta.url);
const vectors = JSON.parse(readFileSync(new URL("fixtures/placement.vectors.json", pack), "utf8")).vectors as Array<{
  name: string; output: { path: string; mode: "create" | "replace"; baseEtag: string | null };
  server: { present: boolean; etag?: string; excluded?: boolean }; inputChanged: boolean;
  decision: "place" | "sibling" | "refused" | "not_attempted"; siblingPath: string | null; reason: string | null;
}>;

test("every placement vector of the pack decides as frozen, sibling names included", () => {
  assert.ok(vectors.length >= 10);
  for (const vector of vectors) {
    const decided = decidePlacement(vector.output, vector.server, vector.inputChanged);
    assert.equal(decided.decision, vector.decision, vector.name);
    assert.equal(decided.reason, vector.reason, vector.name);
    if (vector.siblingPath) assert.equal(siblingPath(vector.output.path, "2026-10-04", "9d0e1f2a-3b4c-4d5e-9f6a-8b9c0d1e2f3a"), vector.siblingPath, vector.name);
  }
  assert.equal(siblingPath(".gitignore", "2026-10-05", "abcdef12-0000-4000-8000-000000000000"), ".gitignore (T 2026-10-05 abcdef12)");
  assert.equal(siblingPath("a.b/c.tar.gz", "2026-10-05", "abcdef12-0000-4000-8000-000000000000"), "a.b/c.tar (T 2026-10-05 abcdef12).gz");
});

// The same list as SQL's atum_private.cloud_workspace_excluded (0178's pgTAP holds the same vectors).
const EXCLUDED = [".hermes/plugins/x.py", "notes/.env", ".env.local", ".envrc", "a/b/state.db", "state.db-wal", "cache.sqlite3", "x-journal",
  "id_ed25519", "id_rsa.pub", "keys/k.pem", ".git/config", "node_modules/x/index.js", "Venv/bin/python", ".DS_Store", "._brief.md",
  "~$doc.docx", ".~lock.x#", "doc.md~", ".x.swp", ".atum-drive-journal.db", ".sync_abc.db", ".atum/tasks/x.json", "A/.SSH/config"];
const KEPT = ["notes/a.md", "brief.md", "Cargo.lock", "package-lock.json", ".github/workflows/ci.yml", "NOTES",
  "reports/2026/brief (T 2026-10-04 9d0e1f2a).md", "db.md", "environment.txt", "venv.md"];

test("the exclusion list keeps secrets, databases, engine journals and the transaction area out", () => {
  for (const path of EXCLUDED) assert.equal(excluded(path), true, path);
  for (const path of KEPT) assert.equal(excluded(path), false, path);
});

test("a workspace path never leaves its folder", () => {
  for (const path of ["brief.md", "notes/a.md", "Tài liệu/ghi chú.md", ".atum/artifacts/x/y"]) assert.equal(validPath(path), true, path);
  for (const path of ["", "/abs", "dir/", "../x", "a/../b", "a//b", "./a", "a\\b", "a\u0000b", "x".repeat(1025),
    Array.from({ length: 17 }, () => "d").join("/")]) assert.equal(validPath(path), false, JSON.stringify(path).slice(0, 30));
});

test("a transaction's result: unknown, then a stale input, then a sibling", () => {
  assert.equal(commitResult(["placed", "placed"], []), "committed");
  assert.equal(commitResult(["placed", "sibling"], []), "committed_with_siblings");
  assert.equal(commitResult(["sibling"], [{ actual: "\"v2\"" }]), "committed_with_siblings");
  assert.equal(commitResult(["sibling"], [{ actual: "absent" }]), "stale_inputs");
  assert.equal(commitResult(["sibling", "unknown"], [{ actual: "absent" }]), "unknown");
  assert.equal(commitResult(["placed", "not_attempted"], []), "unknown");
  assert.equal(commitResult([], []), "committed");
});

test("the broker's refusals are the pack's error envelopes", () => {
  const fixture = (file: string) => JSON.parse(readFileSync(new URL(`fixtures/${file}`, pack), "utf8"));
  assert.deepEqual(wsError(new WorkspaceError("excluded_name")), fixture("excluded-name.error.json"));
  assert.deepEqual(wsError(new WorkspaceError("stale_term")), fixture("stale-term.error.json"));
  assert.deepEqual(wsError(new WorkspaceError("conflict", 412)), fixture("etag-conflict.error.json"), "a read pinned to a changed ETag");
  for (const reason of WS_REASONS) assert.match(wsError(new WorkspaceError(reason)).error, /^matrix_(400|403|404|409|412|503)$/u, reason);
});
