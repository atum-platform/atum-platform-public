import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import test, { type TestContext } from "node:test";

import { companyFileStorage } from "../src/company-file-storage.ts";
import { fakeOpenCloud, SERVICE_ACCOUNT } from "./fake-opencloud.ts";

async function storage(t: TestContext) {
  const cloud = await fakeOpenCloud();
  t.after(cloud.close);
  const config = { ...cloud.config, serviceAccountId: SERVICE_ACCOUNT.id, serviceAccountSecret: SERVICE_ACCOUNT.secret };
  const controller = new AbortController();
  const { shared } = await companyFileStorage(config, controller.signal);
  const space = cloud.storage + "$" + cloud.space;
  const hash = (bytes: Buffer) => {
    const file = cloud.put("Shared/f.md", bytes);
    return shared.hashAt(space, "f.md", { resource: file.id, etag: file.etag, size: bytes.length });
  };
  return { cloud, shared, space, hash, controller };
}

test("B0-23: full digests and strict text verdicts, including final decoder flush", async t => {
  const { hash } = await storage(t);
  const cases: [Buffer, boolean][] = [
    [Buffer.from("Xin chào 🌍"), true], [Buffer.from("\ufefftext"), true], [Buffer.alloc(0), true],
    [Buffer.from("\ufeffh", "utf16le"), false], [Buffer.from("a\0b"), false], [Buffer.from("café", "latin1"), false],
    [Buffer.from("eda080", "hex"), false], [Buffer.from("c0af", "hex"), false],
    [Buffer.from("e282", "hex"), false], [Buffer.from("f4908080", "hex"), false],
  ];
  for (const [bytes, text] of cases) {
    assert.deepEqual(await hash(bytes), { sha256: createHash("sha256").update(bytes).digest("hex"), text });
  }
});

// The fixture pack lands with migration 0659. Isolated Drive checkouts still
// exercise the independent cases above. Assembly must include the whole pack.
const fixtures = process.env.ATUM_TEST_BRAIN_TEXT_DIR ??
  join(import.meta.dirname, "../../cloud-host-bridge/fixtures/company-brain/text");
if (process.env.ATUM_TEST_BRAIN_TEXT_DIR || existsSync(fixtures) ||
    existsSync(join(import.meta.dirname, "../../../supabase/migrations/0659_company_gbrain_u3b_v1.sql"))) {
  test("B0-23: each shared projection fixture has exactly the expected hashAt verdict", async t => {
    const { hash } = await storage(t);
    const expected = JSON.parse(readFileSync(join(fixtures, "expected.json"), "utf8"));
    const files = readdirSync(fixtures).filter(name => name.endsWith(".bin")).sort();
    assert.ok(files.length >= 10);
    assert.deepEqual(files, Object.keys(expected).sort());
    for (const name of files) {
      const bytes = readFileSync(join(fixtures, name));
      assert.deepEqual(await hash(bytes), { sha256: createHash("sha256").update(bytes).digest("hex"), text: expected[name] }, name);
    }
  });
}

test("split code points decode, but a short, oversized or broken stream never gives a text verdict", async t => {
  const { hash } = await storage(t);
  const bytes = Buffer.from("🌍");
  const reply = (chunks: Buffer[], drop = false) => new Response(new ReadableStream({
    pull(controller) {
      if (chunks.length) controller.enqueue(chunks.shift()!);
      else if (drop) controller.error(Error("dropped"));
      else controller.close();
    },
  }));
  let response = reply([...bytes].map(b => Buffer.from([b])));
  t.mock.method(globalThis, "fetch", async () => response);
  assert.deepEqual(await hash(bytes), { sha256: createHash("sha256").update(bytes).digest("hex"), text: true });
  response = reply([bytes.subarray(0, 2)]);
  await assert.rejects(hash(bytes), /metadata_mismatch/);
  response = reply([bytes, Buffer.from("!")]);
  await assert.rejects(hash(bytes), /size_limit/);
  response = reply([Buffer.from([255, 0])], true);
  await assert.rejects(hash(bytes), /dropped/);
});

test("a post-read etag or provider id change overrides invalid encoding, and expired work stops before CS3", async t => {
  const { cloud, shared, space, hash, controller } = await storage(t);
  const bytes = Buffer.from([255]);
  const realFetch = fetch;
  let replace = false;
  t.mock.method(globalThis, "fetch", async (...args: Parameters<typeof fetch>) => {
    const result = await realFetch(...args);
    const file = cloud.at("Shared/f.md")!;
    if (replace) {
      cloud.remove("Shared/f.md");
      cloud.put("Shared/f.md", bytes).etag = file.etag;
    } else file.etag = "changed";
    return result;
  });
  await assert.rejects(hash(bytes), /version_changed/);
  replace = true;
  await assert.rejects(hash(bytes), /version_changed/);
  const previous = cloud.at("Shared/f.md")!;
  await assert.rejects(shared.readAt(space, "f.md", { resource: previous.id, size: bytes.length,
    etag: previous.etag, sha256: createHash("sha256").update(bytes).digest("hex") }), /version_changed/);
  assert.equal((await shared.stat(space, ""))?.type, 2);
  for (const path of ["/", "/Shared", "Shared/", "../Leadership", "x//y", "x\\y"])
    await assert.rejects(shared.stat(space, path), /path_invalid/);
  controller.abort();
  const count = cloud.state.calls.length;
  await assert.rejects(shared.list(space, ""), { name: "AbortError" });
  await assert.rejects(hash(bytes), { name: "AbortError" });
  assert.equal(cloud.state.calls.length, count);
});
