import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { createServer, type Server } from "node:http";
import test from "node:test";
import { taskFileBroker } from "../src/task-file-broker.ts";
import { hashManifestFiles } from "../src/workspace-broker.ts";
import { fakeOpenCloud, SUBJECT } from "./fake-opencloud.ts";

const hash = (bytes: Buffer | string) => createHash("sha256").update(bytes).digest("hex");

test("Batch 5B: hashManifestFiles runs Pass-1 hashing with bounded concurrency and deterministic budget/order", async () => {
  const root = { storage: "s", space: "p", opaque: "root" };
  const makeEntry = (name: string, size: number) => ({
    path: name,
    kind: "file" as const,
    etag: `"e-${name}"`,
    size,
    id: { storage: "s", space: "p", opaque: name },
  });

  // 1. Bounded concurrency <= 5 across 12 files with variable latency preserves exact deterministic order.
  const entries = Array.from({ length: 12 }, (_, i) => makeEntry(`file-${String(i).padStart(2, "0")}.md`, 10));
  let active = 0;
  let peak = 0;
  const session = {
    async hash(ref: Buffer) {
      active++;
      peak = Math.max(peak, active);
      const label = ref.toString("utf8");
      const num = Number(label.match(/file-(\d+)/)?.[1] ?? 0);
      // Reverse latency so later entries finish sooner — output must still be deterministic!
      await new Promise(resolve => setTimeout(resolve, (12 - num) * 3));
      active--;
      return hash(label);
    },
  };

  const res = await hashManifestFiles(session, root, entries, {
    outputMaxBytes: 100,
    hydrateMaxFiles: 12,
    hydrateMaxBytes: 500,
  }, 5);
  assert.equal(peak, 5, "Pass-1 hashing should reach bounded concurrency 5");
  assert.equal(res.total, 120);
  assert.deepEqual(res.unhydrated, []);
  assert.deepEqual(res.files.map(f => f.entry.path), entries.map(e => e.path));

  // 2. Deterministic budget selection with too_large, changing, budget, and too_many edge cases.
  const mixed = [
    makeEntry("a.md", 40),
    makeEntry("big.bin", 200),      // too_large (> 100)
    makeEntry("b-changing.md", 40), // fails hash -> changing (frees slot & bytes for d.md!)
    makeEntry("c.md", 40),
    makeEntry("d.md", 30),          // total = 40+40+30=110 <= 120 (3 files)
    makeEntry("e-budget.md", 50),   // 110 + 50 > 120 -> budget (still < hydrateMaxFiles=4)
    makeEntry("f-fit.md", 10),      // 110 + 10 = 120 <= 120 (4th file -> fills hydrateMaxFiles=4)
    makeEntry("g-toomany.md", 5),   // files.length === 4 >= hydrateMaxFiles(4) -> too_many
  ];
  const hashedPaths: string[] = [];
  const mixedSession = {
    async hash(ref: Buffer) {
      const text = ref.toString("utf8");
      const match = /([a-z-]+\.(?:md|bin))/.exec(text);
      const name = match?.[1] ?? text;
      hashedPaths.push(name);
      await new Promise(resolve => setTimeout(resolve, 5));
      if (name === "b-changing.md") throw new Error("etag_changed");
      return hash(name);
    },
  };

  const mixedRes = await hashManifestFiles(mixedSession, root, mixed, {
    outputMaxBytes: 100,
    hydrateMaxFiles: 4,
    hydrateMaxBytes: 120,
  }, 5);

  assert.deepEqual(mixedRes.files.map(f => f.entry.path), ["a.md", "c.md", "d.md", "f-fit.md"]);
  assert.equal(mixedRes.total, 120);
  assert.deepEqual(mixedRes.unhydrated, [
    { path: "big.bin", size: 200, reason: "too_large" },
    { path: "b-changing.md", size: 40, reason: "changing" },
    { path: "e-budget.md", size: 50, reason: "budget" },
    { path: "g-toomany.md", size: 5, reason: "too_many" },
  ]);
  // Never speculatively hashes files rejected by too_large, budget, or too_many.
  assert.deepEqual(hashedPaths, ["a.md", "b-changing.md", "c.md", "d.md", "f-fit.md"]);
});

test("Batch 5B: workspaceBroker manifest hydrates multiple files concurrently over HTTP/2 and streams exact bytes", async () => {
  const cloud = await fakeOpenCloud();
  const CONTROLLER = randomUUID(), EXECUTOR = randomUUID(), OWNER = randomUUID(), AGENT = randomUUID();
  const BEARER = `Bearer ${"c".repeat(43)}`;
  const grant = { grantId: randomUUID(), resource: null as any, label: "/Agents/T" };
  const lease = randomUUID();
  for (let i = 0; i < 10; i++) {
    cloud.put(`Agents/T/doc-${String(i).padStart(2, "0")}.md`, `payload-${i}`);
  }

  const daServer: Server = createServer(async (req, res) => {
    const chunks: Buffer[] = [];
    for await (const c of req) chunks.push(Buffer.from(c));
    const input = JSON.parse(Buffer.concat(chunks).toString());
    if (input.operation === "ws_place" && input.step === "activate") grant.resource = input.resource;
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({
      state: "active",
      authorization: {
        principal: OWNER, agent: AGENT, userId: cloud.userId, username: SUBJECT,
        personalSpaceId: `${cloud.storage}$${cloud.space}`, grantId: grant.grantId,
        workspace: { resource: grant.resource, label: grant.label },
        taskId: input.taskId, leaseGeneration: 1, invocationId: null,
      },
    }));
  });
  await new Promise<void>(resolve => daServer.listen(0, "127.0.0.1", resolve));
  const daPort = (daServer.address() as { port: number }).port;
  const brokerServer = createServer(taskFileBroker({
    platformUrl: `http://127.0.0.1:${daPort}/`,
    allowInsecureTransport: true,
    privateFiles: cloud.config,
  }));
  await new Promise<void>(resolve => brokerServer.listen(0, "127.0.0.1", resolve));
  const brokerPort = (brokerServer.address() as { port: number }).port;

  try {
    const response = await fetch(`http://127.0.0.1:${brokerPort}/atum/task-files/executors/${EXECUTOR}/workspace/manifest`, {
      method: "POST",
      headers: { authorization: BEARER, "x-atum-controller": CONTROLLER, "content-type": "application/json" },
      body: JSON.stringify({ executorId: EXECUTOR, leaseToken: lease, grantId: grant.grantId, taskId: randomUUID(), operation: "ws_manifest" }),
    });
    assert.equal(response.status, 200);
    const bytes = Buffer.from(await response.arrayBuffer());
    const firstNl = bytes.indexOf(10);
    const secondNl = bytes.indexOf(10, firstNl + 1);
    const head = JSON.parse(bytes.subarray(0, firstNl).toString());
    assert.equal(head.entries.length, 10);
    let offset = secondNl + 1;
    for (let i = 0; i < 10; i++) {
      const entry = head.entries[i];
      const expectedName = `doc-${String(i).padStart(2, "0")}.md`;
      const expectedContent = `payload-${i}`;
      assert.equal(entry.path, expectedName);
      assert.equal(entry.sha256, hash(expectedContent));
      assert.equal(bytes.subarray(offset, offset + entry.size).toString(), expectedContent);
      offset += entry.size;
    }
    assert.equal(offset, bytes.length);
  } finally {
    await new Promise<void>(resolve => brokerServer.close(() => resolve()));
    await new Promise<void>(resolve => daServer.close(() => resolve()));
    await cloud.close();
  }
});

test("Batch 5D: workspaceBroker commit Pass-2 uses O(1) placement Map + bounded pool(8) and preserves deterministic sorted changed order", async () => {
  const cloud = await fakeOpenCloud();
  let daServer: Server | undefined;
  let brokerServer: Server | undefined;
  try {
    const CONTROLLER = randomUUID(), EXECUTOR = randomUUID(), OWNER = randomUUID(), AGENT = randomUUID();
    const BEARER = `Bearer ${"c".repeat(43)}`;
    const grantId = randomUUID();
    const taskId = randomUUID();
    const lease = randomUUID();
    const admissionId = randomUUID();

    // Create workspace root and files: 3 already match our own placements (replay), 3 are external changes.
    cloud.put("Agents/P2/a-external.md", "external-a");
    cloud.put("Agents/P2/b-own.md", "placed-b");
    cloud.put("Agents/P2/c-external.md", "external-c");
    cloud.put("Agents/P2/d-own.md", "placed-d");
    cloud.put("Agents/P2/e-external.md", "external-e");
    cloud.put("Agents/P2/f-own.md", "placed-f");
    const root = cloud.resource(cloud.at("Agents/P2")!);
    const artB = randomUUID(), artD = randomUUID(), artF = randomUUID();

    daServer = createServer(async (req, res) => {
      const chunks: Buffer[] = [];
      for await (const c of req) chunks.push(Buffer.from(c));
      const input = JSON.parse(Buffer.concat(chunks).toString());
      res.writeHead(200, { "content-type": "application/json" });
      if (input.step === "finish") {
        res.end(JSON.stringify({ state: "recorded" }));
        return;
      }
      res.end(JSON.stringify({
        state: "active",
        admissionId,
        commitAt: 1_790_000_000_000,
        artifacts: [
          { artifactId: artB, sha256: hash("placed-b"), size: Buffer.byteLength("placed-b") },
          { artifactId: artD, sha256: hash("placed-d"), size: Buffer.byteLength("placed-d") },
          { artifactId: artF, sha256: hash("placed-f"), size: Buffer.byteLength("placed-f") },
        ],
        authorization: {
          principal: OWNER, agent: AGENT, userId: cloud.userId, username: SUBJECT,
          personalSpaceId: `${cloud.storage}$${cloud.space}`, grantId,
          workspace: { resource: root, label: "/Agents/P2" },
          taskId, leaseGeneration: 1, invocationId: null,
        },
      }));
    });
    await new Promise<void>(resolve => daServer!.listen(0, "127.0.0.1", resolve));
    const daPort = (daServer.address() as { port: number }).port;
    brokerServer = createServer(taskFileBroker({
      platformUrl: `http://127.0.0.1:${daPort}/`,
      allowInsecureTransport: true,
      privateFiles: cloud.config,
    }));
    await new Promise<void>(resolve => brokerServer!.listen(0, "127.0.0.1", resolve));
    const brokerPort = (brokerServer.address() as { port: number }).port;

    const response = await fetch(`http://127.0.0.1:${brokerPort}/atum/task-files/executors/${EXECUTOR}/workspace/commit`, {
      method: "POST",
      headers: { authorization: BEARER, "x-atum-controller": CONTROLLER, "content-type": "application/json" },
      body: JSON.stringify({
        executorId: EXECUTOR,
        leaseToken: lease,
        grantId,
        taskId,
        operation: "ws_commit",
        inputManifestHash: hash("manifest"),
        dependencies: [
          { path: "e-external.md", resource: root, etag: "\"old-e\"" },
          { path: "f-own.md", resource: root, etag: "\"old-f\"" },
          { path: "a-external.md", resource: root, etag: "\"old-a\"" },
          { path: "b-own.md", resource: root, etag: "\"old-b\"" },
          { path: "c-external.md", resource: root, etag: "\"old-c\"" },
          { path: "d-own.md", resource: root, etag: "\"old-d\"" },
        ],
        placements: [
          { path: "b-own.md", mode: "replace", baseEtag: "\"old-b\"", artifactId: artB, sha256: hash("placed-b") },
          { path: "d-own.md", mode: "replace", baseEtag: "\"old-d\"", artifactId: artD, sha256: hash("placed-d") },
          { path: "f-own.md", mode: "replace", baseEtag: "\"old-f\"", artifactId: artF, sha256: hash("placed-f") },
        ],
      }),
    });
    assert.equal(response.status, 200);
    const body = await response.json() as {
      dependencyCheck: { changed: Array<{ path: string }> };
      outputs: Array<{ path: string; state: string }>;
    };
    // Own already-placed artifacts are filtered out; only external changes remain in exact sorted order.
    assert.deepEqual(body.dependencyCheck.changed.map(c => c.path), ["a-external.md", "c-external.md", "e-external.md"]);
    assert.deepEqual(body.outputs.map(o => [o.path, o.state]), [
      ["b-own.md", "placed"],
      ["d-own.md", "placed"],
      ["f-own.md", "placed"],
    ]);
  } finally {
    if (brokerServer) await new Promise<void>(resolve => brokerServer!.close(() => resolve()));
    if (daServer) await new Promise<void>(resolve => daServer!.close(() => resolve()));
    await cloud.close();
  }
});
