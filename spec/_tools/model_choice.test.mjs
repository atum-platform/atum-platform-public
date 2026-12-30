import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const tools = dirname(fileURLToPath(import.meta.url));
const source = join(dirname(tools), "model-choice", "v1");
const checkers = {
  python: ["python3", join(tools, "contract_pack.py")],
  node: [process.execPath, join(tools, "contract_pack.mjs")],
};

function mutate(name, change, violation) {
  test(name, () => {
    const root = mkdtempSync(join(tmpdir(), "model-choice-boundary-"));
    const pack = join(root, "v1");
    try {
      cpSync(source, pack, { recursive: true });
      const file = join(pack, "fixtures", "offer-mac.json");
      const body = JSON.parse(readFileSync(file, "utf8"));
      change(body);
      writeFileSync(file, JSON.stringify(body, null, 2) + "\n");
      const digest = spawnSync(process.execPath, [checkers.node[1], "--print-digest", pack], { encoding: "utf8" });
      assert.equal(digest.status, 0, digest.stderr);
      writeFileSync(join(pack, "PINNED-SHA256"), digest.stdout);
      for (const [checker, [command, script]] of Object.entries(checkers)) {
        const result = spawnSync(command, [script, pack], { encoding: "utf8" });
        assert.notEqual(result.status, 0, `${checker} accepted the mutation`);
        assert.match(result.stdout + result.stderr, violation, `${checker} refused for the wrong reason`);
      }
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
}

for (const key of ["accessToken", "Refresh_TOKEN", "longSECRETkey", "nested_api_key", "customAuthorization", "passwordValue", "prefix\naccessToken"]) {
  mutate(`both checkers reject ${JSON.stringify(key)} through arrays at depth five`, (body) => {
    body.connections[0].models[0].extra = [{ detail: { [key]: "synthetic-only" } }];
  }, /forbidden_field/u);
}

test("both checkers validate per-agent dictionary values and keys", () => {
  const root = mkdtempSync(join(tmpdir(), "model-choice-agent-map-"));
  try {
    for (const [key, value] of [["bad-key", { v: 2, source: "atum", model: "nguyet-thuc" }], ["11111111-1111-4111-8111-111111111111", 42]]) {
      const pack = join(root, "v1");
      cpSync(source, pack, { recursive: true });
      const file = join(pack, "fixtures", "choice-agents.json");
      const body = JSON.parse(readFileSync(file, "utf8"));
      body.agents = { [key]: value };
      writeFileSync(file, JSON.stringify(body, null, 2) + "\n");
      const digest = spawnSync(process.execPath, [checkers.node[1], "--print-digest", pack], { encoding: "utf8" });
      assert.equal(digest.status, 0, digest.stderr);
      writeFileSync(join(pack, "PINNED-SHA256"), digest.stdout);
      for (const [checker, [command, script]] of Object.entries(checkers)) {
        const result = spawnSync(command, [script, pack], { encoding: "utf8" });
        assert.notEqual(result.status, 0, `${checker} accepted invalid agent map`);
        assert.match(result.stdout + result.stderr, /variant/u);
      }
      rmSync(pack, { recursive: true, force: true });
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

for (const field of ["additional", "additionalKeys"]) {
  test(`both checkers reject unresolved ${field} refs in unused dictionary declarations`, () => {
    const root = mkdtempSync(join(tmpdir(), "model-choice-schema-ref-"));
    const pack = join(root, "v1");
    try {
      cpSync(source, pack, { recursive: true });
      const file = join(pack, "contract.json");
      const contract = JSON.parse(readFileSync(file, "utf8"));
      contract.types.UnusedDictionary = { type: "object", [field]: { ref: "MissingDictionaryType" } };
      writeFileSync(file, JSON.stringify(contract, null, 2) + "\n");
      const digest = spawnSync(process.execPath, [checkers.node[1], "--print-digest", pack], { encoding: "utf8" });
      assert.equal(digest.status, 0, digest.stderr);
      writeFileSync(join(pack, "PINNED-SHA256"), digest.stdout);
      for (const [checker, [command, script]] of Object.entries(checkers)) {
        const result = spawnSync(command, [script, pack], { encoding: "utf8" });
        assert.notEqual(result.status, 0, `${checker} accepted unresolved dictionary ref`);
        assert.match(result.stdout + result.stderr, /unknown type MissingDictionaryType/u);
      }
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
}
