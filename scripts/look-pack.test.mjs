import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

import { appRegistrationDigest, configuredAppRegistration } from "../apps/shell/src/lib/app-registration.ts";

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const execFileAsync = promisify(execFile);
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;

function withSubmissionFile(fn) {
  const dir = mkdtempSync(join(tmpdir(), "atum-look-pack-test-"));
  const packPath = join(dir, "pack.submission.json");
  writeFileSync(packPath, JSON.stringify({
    profile: "atum.look-pack/1",
    name: { vi: "Thử nghiệm", en: "Test Pack" },
    accent: { light: "#D8612F", dark: null },
    chat: null,
    start_card: null,
    regions: {},
  }, null, 2));
  return Promise.resolve().then(() => fn(packPath)).finally(() => {
    rmSync(dir, { recursive: true, force: true });
  });
}

function runLookPack(args, extraEnv = {}) {
  return execFileAsync(
    process.execPath,
    ["--conditions=react-server", "--experimental-strip-types", "scripts/look-pack.mjs", ...args],
    {
      cwd: REPO_ROOT,
      env: {
        PATH: process.env.PATH,
        HOME: process.env.HOME,
        ...extraEnv,
      },
    },
  );
}

test("scripts/look-pack.mjs has zero imports of seeds.ts and seeds.ts is removed (P2-1 / B6)", () => {
  const source = readFileSync(join(REPO_ROOT, "scripts/look-pack.mjs"), "utf8");
  assert.equal(source.includes("seeds.ts"), false);
  assert.equal(source.includes("LOOK_PACK_SEEDS"), false);
  assert.equal(existsSync(join(REPO_ROOT, "apps/shell/src/lib/look-packs/seeds.ts")), false);
  assert.equal(existsSync(join(REPO_ROOT, "apps/shell/src/lib/look-packs/seed-packs.json")), false);
  assert.equal(existsSync(join(REPO_ROOT, "supabase/seeds/look-packs/seed-packs.json")), true);
});

test("dry-run without Supabase credentials falls back to randomUUID() and version 1", async () => {
  await withSubmissionFile(async packPath => {
    const { stdout } = await runLookPack([
      "import",
      "--app", "moon",
      "--pack", packPath,
    ]);
    const output = JSON.parse(stdout);
    assert.equal(output.state, "dry_run");
    assert.match(output.pack.pack_id, UUID_RE);
    assert.equal(output.pack.version, 1);
    assert.equal(output.pack.publisher.kind, "app");
    assert.equal(output.pack.publisher.app_id, "00000000-0000-4000-8000-000000000002");
  });
});

test("dry-run with Supabase credentials reads look_pack_status, wires --manifest-digest, and never mutates", async () => {
  await withSubmissionFile(async packPath => {
    const requests = [];
    const existingPackId = "11111111-2222-4333-8444-555555555555";
    let statusResponse = { pack_id: existingPackId, next_version: 4, published: null, pending: null };

    const moonDigest = appRegistrationDigest(configuredAppRegistration("moon", {}));
    let statusCode = 200;

    const server = createServer((req, res) => {
      const chunks = [];
      req.on("data", chunk => chunks.push(chunk));
      req.on("end", () => {
        const bodyText = Buffer.concat(chunks).toString("utf8");
        const body = bodyText ? JSON.parse(bodyText) : null;
        requests.push({ method: req.method, url: req.url, body });

        if (req.url?.startsWith("/storage/")) {
          res.writeHead(500, { "content-type": "application/json" });
          res.end(JSON.stringify({ error: "dry_run_must_not_touch_storage" }));
          return;
        }
        if (req.url === "/rest/v1/rpc/look_pack_status") {
          res.writeHead(statusCode, { "content-type": "application/json" });
          res.end(JSON.stringify(statusResponse));
          return;
        }
        res.writeHead(500, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: `unexpected_rpc:${req.url}` }));
      });
    });

    await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
    const { port } = server.address();
    const baseEnv = {
      NEXT_PUBLIC_SUPABASE_URL: `http://127.0.0.1:${port}`,
      SUPABASE_SERVICE_ROLE_KEY: "test-service-role-key",
    };

    try {
      await assert.rejects(runLookPack([
        "import", "--app", "moon", "--pack", packPath, "--dry-run", "--apply",
      ], baseEnv), /cannot pass both/);
      assert.deepEqual(requests, []);

      // 1. Existing pack in DB: adopts pack_id and next_version from look_pack_status.
      const existingRun = await runLookPack([
        "import",
        "--app", "moon",
        "--pack", packPath,
      ], baseEnv);
      const existingOutput = JSON.parse(existingRun.stdout);
      assert.equal(existingOutput.state, "dry_run");
      assert.equal(existingOutput.pack.pack_id, existingPackId);
      assert.equal(existingOutput.pack.version, 4);
      assert.deepEqual(requests.map(r => r.url), ["/rest/v1/rpc/look_pack_status"]);
      assert.deepEqual(requests[0].body, {
        p_publisher_kind: "app",
        p_app_id: "00000000-0000-4000-8000-000000000002",
        p_pack_key: "moon",
      });

      // 2. Pack not yet in DB (null status): falls back cleanly to randomUUID() / version 1.
      requests.length = 0;
      statusResponse = null;
      const freshRun = await runLookPack([
        "import",
        "--app", "moon",
        "--pack", packPath,
      ], baseEnv);
      const freshOutput = JSON.parse(freshRun.stdout);
      assert.equal(freshOutput.state, "dry_run");
      assert.match(freshOutput.pack.pack_id, UUID_RE);
      assert.notEqual(freshOutput.pack.pack_id, existingPackId);
      assert.equal(freshOutput.pack.version, 1);
      assert.deepEqual(requests.map(r => r.url), ["/rest/v1/rpc/look_pack_status"]);

      // A Supabase-only dry run matches the bundled digest locally. Only the
      // separate PostgreSQL authority (native harness) can fetch a DB-only document.
      requests.length = 0;
      statusResponse = { pack_id: existingPackId, next_version: 2, published: null, pending: null };
      const args = ["import", "--app", "moon", "--pack", packPath, "--manifest-digest", moonDigest];
      const pinned = JSON.parse((await runLookPack(args, baseEnv)).stdout);
      assert.equal(pinned.pack.pack_id, existingPackId);
      assert.equal(pinned.pack.version, 2);
      assert.deepEqual(requests.map(r => r.url), ["/rest/v1/rpc/look_pack_status"]);

      requests.length = 0;
      statusCode = 500;
      statusResponse = { message: "read failed" };
      await assert.rejects(runLookPack(args, baseEnv), error => {
        assert.match(error.stderr, /look_pack_status_failed/);
        assert.equal(error.stdout, "");
        assert.ok(!error.stderr.includes(baseEnv.SUPABASE_SERVICE_ROLE_KEY));
        return true;
      });
      assert.deepEqual(requests.map(r => r.url), ["/rest/v1/rpc/look_pack_status"]);
    } finally {
      server.closeAllConnections?.();
      await new Promise(resolve => server.close(resolve));
    }
  });
});
