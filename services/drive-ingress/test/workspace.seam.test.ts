import { fork } from "node:child_process";
import { once } from "node:events";
import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { createServer, type Server } from "node:http";
import test from "node:test";
import { taskFileBroker } from "../src/task-file-broker.ts";
import { commitResponse, manifestResponse, stageResponse, transactionManifest } from "../src/workspace-contract.ts";
import { fakeOpenCloud, SUBJECT } from "./fake-opencloud.ts";

// The workspace routes end to end over real HTTP: the controller's requests, a DA that answers as
// supabase/migrations/0178 does (the real SQL is the env-gated workspace-sql seam and 0178's
// pgTAP), private CS3 over HTTP/2 gRPC framing and the data gateway (fake-opencloud.ts).

const hash = (bytes: Buffer | string) => createHash("sha256").update(bytes).digest("hex");
const CONTROLLER = randomUUID(), EXECUTOR = randomUUID(), OWNER = randomUUID(), AGENT = randomUUID();
const BEARER = `Bearer ${"c".repeat(43)}`;

interface DaTask { taskId: string; state: string; admission?: string; request?: string; result?: unknown; placements?: any[]; inputManifestHash?: string; record?: string }
function fakeDa(cloud: Awaited<ReturnType<typeof fakeOpenCloud>>) {
  const grant = { grantId: randomUUID(), state: "pending" as "pending" | "active" | "revoked", resource: null as null | { storage: string; space: string; opaque: string }, label: "/Agents/T" };
  const lease = randomUUID();
  const tasks = new Map<string, DaTask>(), artifacts = new Map<string, Map<string, { sha256: string; size: number }>>();
  const state = { live: true, guards: 0, failGuardAt: 0, calls: [] as string[], finishes: [] as any[], commits: [] as any[], largest: 0 };
  const authorization = (taskId: string) => ({ principal: OWNER, agent: AGENT, userId: cloud.userId, username: SUBJECT,
    personalSpaceId: `${cloud.storage}$${cloud.space}`, grantId: grant.grantId, workspace: { resource: grant.resource, label: grant.label },
    taskId, leaseGeneration: 3, invocationId: null });
  const denied = (reason: string) => ({ state: "denied", reason });
  const answer = (input: any): unknown => {
    const label = input.operation === "ws_place" ? `ws_place:${input.step}` : input.operation;
    state.calls.push(label);
    if (input.executorId !== EXECUTOR) return { status: 400, body: { error: "matrix_400", details: { reason: "invalid" } } };
    const finish = label === "ws_place:finish";
    if (!finish && (!state.live || input.leaseToken !== lease)) return denied("stale_term");
    if (input.grantId !== grant.grantId) return denied("not_found");
    if (grant.state === "revoked" && !finish) return denied("grant_revoked");
    let task = tasks.get(input.taskId);
    if (label === "ws_manifest") {
      if (!task) tasks.set(input.taskId, task = { taskId: input.taskId, state: "open" });
      else if (task.state !== "open") return denied("conflict");
      return { state: "active", authorization: authorization(input.taskId) };
    }
    if (!task) return denied("not_found");
    switch (label) {
      case "ws_place:activate":
        if (grant.state === "pending" || JSON.stringify(input.previous) === JSON.stringify(grant.resource)) { grant.state = "active"; grant.resource = input.resource; }
        else if (JSON.stringify(input.resource) !== JSON.stringify(grant.resource)) return denied("conflict");
        return { state: "active", authorization: authorization(input.taskId) };
      case "ws_read": return { state: "active", authorization: authorization(input.taskId), read: { resource: input.resource, etag: input.etag } };
      case "ws_stage": {
        if (!["open", "staged"].includes(task.state)) return denied("conflict");
        const staged = artifacts.get(task.taskId) ?? new Map();
        const prior = staged.get(input.artifactId);
        if (prior && (prior.sha256 !== input.sha256 || prior.size !== input.size)) return denied("conflict");
        staged.set(input.artifactId, { sha256: input.sha256, size: input.size }); artifacts.set(task.taskId, staged); task.state = "staged";
        return { state: "active", authorization: authorization(input.taskId), artifactId: input.artifactId };
      }
      case "ws_commit": {
        state.commits.push(input);
        const request = JSON.stringify(input);
        if (["committed", "committed_with_siblings", "stale_inputs", "unknown"].includes(task.state))
          return task.request === request ? { state: "terminal", result: task.result } : denied("conflict");
        if (task.state === "checking" && task.request !== request) return denied("conflict");
        const staged = artifacts.get(task.taskId) ?? new Map();
        if (input.placements.some((p: any) => staged.get(p.artifactId)?.sha256 !== p.sha256)) return denied("not_found");
        Object.assign(task, { state: "checking", admission: randomUUID(), request, placements: input.placements, inputManifestHash: input.inputManifestHash });
        return { state: "active", authorization: authorization(input.taskId), admissionId: task.admission,
          artifacts: input.placements.map((p: any) => ({ artifactId: p.artifactId, ...staged.get(p.artifactId) })) };
      }
      case "ws_place:guard":
        state.guards++;
        if (state.failGuardAt && state.guards >= state.failGuardAt) return denied("stale_term");
        return task.state === "checking" && task.admission === input.admissionId ? { state: "active", authorization: authorization(input.taskId) } : denied("conflict");
      case "ws_place:finish":
        state.finishes.push(input.result);
        if (task.admission !== input.admissionId) return denied("conflict");
        if (task.state === "checking") { task.state = input.result.result; task.result = input.result; }
        return { state: "recorded" };
      case "ws_place:record": {
        const result = task.result as any;
        if (!result || input.summary.result !== result.result || input.summary.inputManifestHash !== task.inputManifestHash
          || JSON.stringify(input.summary.outputs.map((o: any) => [o.path, o.state]).sort()) !== JSON.stringify(result.outputs.map((o: any) => [o.path, o.state]).sort()))
          return denied("conflict");
        if (task.record && task.record !== input.recordSha256) return denied("conflict");
        task.record = input.recordSha256;
        return { state: "active", authorization: authorization(input.taskId) };
      }
    }
    return { status: 400, body: { error: "matrix_400", details: { reason: "invalid" } } };
  };
  const server: Server = createServer(async (request, response) => {
    assert.equal(request.url, `/api/matrix/v1/cloud/controller/executors/${EXECUTOR}/files`);
    assert.equal(request.headers.authorization, BEARER); assert.equal(request.headers["x-atum-controller"], CONTROLLER);
    const chunks: Buffer[] = []; for await (const chunk of request) chunks.push(Buffer.from(chunk));
    const body = Buffer.concat(chunks);
    // The Shell's controller route reads at most 8 KiB of JSON (matrix-cloud-domain.ts cloudBody).
    state.largest = Math.max(state.largest, body.length);
    const result = (body.length > 8192 ? { status: 400, body: { error: "matrix_400", details: { reason: "invalid" } } }
      : answer(JSON.parse(body.toString()))) as any;
    response.writeHead(result?.status ?? 200, { "content-type": "application/json" });
    response.end(JSON.stringify(result?.status ? result.body : result));
  });
  return { grant, lease, tasks, state, server };
}

async function listen(server: Server) {
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  return `http://127.0.0.1:${(server.address() as { port: number }).port}/`;
}
async function harness(setup?: (cloud: Awaited<ReturnType<typeof fakeOpenCloud>>) => void) {
  const cloud = await fakeOpenCloud();
  setup?.(cloud);
  const da = fakeDa(cloud);
  const config = { platformUrl: await listen(da.server), allowInsecureTransport: true, privateFiles: cloud.config };
  const broker = createServer(taskFileBroker(config));
  const origin = await listen(broker);
  const headers = { authorization: BEARER, "x-atum-controller": CONTROLLER };
  const base = (taskId: string) => ({ executorId: EXECUTOR, leaseToken: da.lease, grantId: da.grant.grantId, taskId });
  const post = (action: string, body: unknown, extra: Record<string, string> = {}) => fetch(`${origin}atum/task-files/executors/${EXECUTOR}/workspace/${action}`,
    { method: "POST", headers: { ...headers, "content-type": "application/json", ...extra }, body: JSON.stringify(body) });
  const manifest = async (taskId: string) => {
    const response = await post("manifest", { ...base(taskId), operation: "ws_manifest" });
    assert.equal(response.status, 200, await response.clone().text());
    const bytes = Buffer.from(await response.arrayBuffer());
    const first = bytes.indexOf(10), second = bytes.indexOf(10, first + 1);
    const head = JSON.parse(bytes.subarray(0, first).toString()), facts = JSON.parse(bytes.subarray(first + 1, second).toString());
    let offset = second + 1;
    const files = new Map<string, Buffer>();
    for (const entry of head.entries.filter((e: any) => e.kind === "file")) { files.set(entry.path, bytes.subarray(offset, offset + entry.size)); offset += entry.size; }
    assert.equal(offset, bytes.length, "exactly the listed files' bytes follow");
    return { head, facts, files };
  };
  const stage = async (taskId: string, content: string | Buffer, artifactId = randomUUID()) => {
    const bytes = Buffer.from(content);
    const request = { ...base(taskId), operation: "ws_stage", artifactId, sha256: hash(bytes), size: bytes.length };
    const response = await fetch(`${origin}atum/task-files/executors/${EXECUTOR}/workspace/stage`, { method: "PUT",
      headers: { ...headers, "content-type": "application/octet-stream", "x-atum-workspace-request": Buffer.from(JSON.stringify(request)).toString("base64url") },
      body: bytes });
    return { response, artifactId, sha256: hash(bytes) };
  };
  const commit = async (taskId: string, placements: unknown[], dependencies: unknown[] = []) =>
    post("commit", { ...base(taskId), operation: "ws_commit", inputManifestHash: "9c".repeat(32), dependencies, placements });
  const close = async () => {
    await new Promise<void>(resolve => broker.close(() => resolve()));
    await new Promise<void>(resolve => da.server.close(() => resolve()));
    await cloud.close();
  };
  return { config, cloud, da, origin, headers, base, post, manifest, stage, commit, close };
}
const today = () => new Date().toISOString().slice(0, 10);

test("workspace admission bounds concurrent body reads and releases slots on failure", async () => {
  const h = await harness();
  try {
    const broker = taskFileBroker(h.config);
    const gate = Promise.withResolvers<void>();
    let active = 0, peak = 0, finished = 0;
    const requests = Array.from({ length: 5 }, () => broker({
      method: "POST", headers: { ...h.headers, "content-type": "application/json" },
      url: `/atum/task-files/executors/${EXECUTOR}/workspace/commit`,
      async *[Symbol.asyncIterator]() {
        peak = Math.max(peak, ++active);
        await gate.promise;
        active--;
        yield Buffer.from("invalid");
      },
    } as never, {
      setHeader() {}, writeHead(status: number) { assert.equal(status, 400); }, end() { finished++; },
    } as never));
    gate.resolve();
    await Promise.all(requests);
    assert.equal(peak, 2);
    assert.equal(finished, 5);
  } finally { await h.close(); }
});

test("the first manifest makes the agent's folder, then lists and hydrates within the frozen bounds", async () => {
  const h = await harness();
  try {
    let first = await h.manifest(randomUUID());
    assert.ok(h.cloud.at("Agents/T"), "the broker made /Agents/T");
    assert.equal(h.da.grant.state, "active");
    assert.deepEqual(h.da.grant.resource, h.cloud.resource(h.cloud.at("Agents/T")!));
    assert.deepEqual(first.head, { entries: [], truncated: false, excluded: 0 });
    assert.deepEqual(first.facts, { v: 1, workspace: { resource: h.da.grant.resource, label: "/Agents/T" }, unhydrated: [] });

    h.cloud.put("Agents/T/notes/a.md", "alpha");
    h.cloud.put("Agents/T/notes/b.md", "beta");
    h.cloud.put("Agents/T/brief.md", "brief v1");
    h.cloud.put("Agents/T/.env", "SECRET=1");
    h.cloud.put("Agents/T/.hermes/plugins/atum-device/__init__.py", "evil()");
    h.cloud.put("Agents/T/state.db", "sqlite");
    h.cloud.put("Agents/T/link", "target", 4);
    h.cloud.put("Agents/T/big.bin", Buffer.alloc(33_554_433, 1));
    h.cloud.put("Agents/Other/secret.md", "not in T's workspace");
    first = await h.manifest(randomUUID());
    assert.equal(manifestResponse(first.head), true, "the head line is exactly the contract's ws_manifest.response");
    assert.deepEqual(first.head.entries.map((e: any) => [e.path, e.kind]),
      [["brief.md", "file"], ["notes", "container"], ["notes/a.md", "file"], ["notes/b.md", "file"]]);
    assert.equal(first.head.excluded, 4, ".env, .hermes/, state.db and the symlink never hydrate");
    assert.equal(first.head.truncated, true, "a file over 32 MiB stays on the server");
    assert.deepEqual(first.facts.unhydrated, [{ path: "big.bin", size: 33_554_433, reason: "too_large" }]);
    assert.equal(first.files.get("notes/a.md")!.toString(), "alpha");
    for (const entry of first.head.entries.filter((e: any) => e.kind === "file")) {
      assert.equal(entry.sha256, hash(first.files.get(entry.path)!), entry.path);
      assert.equal(entry.etag, h.cloud.at(`Agents/T/${entry.path}`)!.etag, entry.path);
    }
  } finally { await h.close(); }
});

test("a file edited between the hash and the stream keeps the framing; its hash tells the reader", async () => {
  const h = await harness(cloud => { cloud.put("Agents/T/a.md", "alpha"); cloud.put("Agents/T/b.md", "beta"); });
  try {
    await h.manifest(randomUUID());
    h.cloud.state.downloads = 0;
    h.cloud.state.changeOnDownload = new Set([3]); // a.md hashed (1), b.md hashed (2), a.md streamed (3)
    const { head, files } = await h.manifest(randomUUID());
    const [a, b] = head.entries;
    assert.equal(files.get("a.md")!.length, 5, "exactly the listed size, so b.md stays framed");
    assert.notEqual(hash(files.get("a.md")!), a.sha256, "the reader sees a.md is not the listed version");
    assert.equal(hash(files.get("b.md")!), b.sha256);
    assert.equal(files.get("b.md")!.toString(), "beta");
  } finally { await h.close(); }
});

test("a deleted workspace folder is made again at the grant's label, and DA learns it replaced the old one", async () => {
  const h = await harness();
  try {
    await h.manifest(randomUUID());
    const old = h.da.grant.resource;
    h.cloud.remove("Agents/T");
    await h.manifest(randomUUID());
    assert.ok(h.cloud.at("Agents/T"));
    assert.notDeepEqual(h.da.grant.resource, old);
    assert.ok(h.da.state.calls.filter(call => call === "ws_place:activate").length === 2);
  } finally { await h.close(); }
});

test("a stage is written once under .atum/artifacts; a repeat is the same artifact; other bytes under its ID are refused", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    await h.manifest(task);
    const staged = await h.stage(task, "the brief");
    assert.equal(staged.response.status, 200);
    const answer = await staged.response.json();
    assert.equal(stageResponse(answer), true);
    assert.deepEqual(answer, { artifactId: staged.artifactId, staged: true });
    assert.equal(h.cloud.at(`Agents/T/.atum/artifacts/${task}/${staged.artifactId}`)!.content.toString(), "the brief");
    const puts = h.cloud.state.puts;
    const again = await h.stage(task, "the brief", staged.artifactId);
    assert.deepEqual(await again.response.json(), { artifactId: staged.artifactId, staged: true });
    assert.equal(h.cloud.state.puts, puts, "a repeat writes nothing");
    const other = await h.stage(task, "other bytes", staged.artifactId);
    assert.equal(other.response.status, 409);
    assert.deepEqual(await other.response.json(), { error: "matrix_409", details: { reason: "conflict" } });
    const forged = await fetch(`${h.origin}atum/task-files/executors/${EXECUTOR}/workspace/stage`, { method: "PUT",
      headers: { ...h.headers, "content-type": "application/octet-stream", "x-atum-workspace-request": Buffer.from(JSON.stringify({
        ...h.base(task), operation: "ws_stage", artifactId: randomUUID(), sha256: hash("claimed"), size: 7 })).toString("base64url") }, body: "differs" });
    assert.equal(forged.status, 400, "the bytes must be what the request says");
  } finally { await h.close(); }
});

test("a commit places what it may, keeps both versions where it may not, and records the outcome", async () => {
  const h = await harness(cloud => { cloud.put("Agents/T/existing.md", "server version"); cloud.put("Agents/T/edit.md", "base"); cloud.put("Agents/T/moved.md", "base"); });
  try {
    const task = randomUUID();
    await h.manifest(task);
    const editBase = h.cloud.at("Agents/T/edit.md")!.etag, movedBase = h.cloud.at("Agents/T/moved.md")!.etag;
    h.cloud.bump("Agents/T/moved.md", "someone else's edit");
    const outputs = [["reports/2026/brief.md", "create", null, "new brief"], ["existing.md", "create", null, "agent version"],
      ["edit.md", "replace", editBase, "edited"], ["moved.md", "replace", movedBase, "agent edit"]] as const;
    const placements = [];
    for (const [path, mode, baseEtag, content] of outputs) {
      const staged = await h.stage(task, content);
      placements.push({ path, mode, baseEtag, artifactId: staged.artifactId, sha256: staged.sha256 });
    }
    const response = await h.commit(task, placements);
    assert.equal(response.status, 200);
    const result = await response.json();
    assert.equal(commitResponse(result), true, "exactly the contract's ws_commit.response");
    const sibling = (path: string) => `${path.replace(/\.md$/, "")} (T ${today()} ${task.slice(0, 8)}).md`;
    assert.deepEqual(result.outputs.map((o: any) => [o.path, o.state, o.siblingPath]), [
      ["reports/2026/brief.md", "placed", null], ["existing.md", "sibling", sibling("existing.md")],
      ["edit.md", "placed", null], ["moved.md", "sibling", sibling("moved.md")]]);
    assert.equal(result.result, "committed_with_siblings");
    assert.equal(h.cloud.at("Agents/T/reports/2026/brief.md")!.content.toString(), "new brief");
    assert.equal(h.cloud.at("Agents/T/existing.md")!.content.toString(), "server version", "every version survives");
    assert.equal(h.cloud.at(`Agents/T/${sibling("existing.md")}`)!.content.toString(), "agent version");
    assert.equal(h.cloud.at("Agents/T/edit.md")!.content.toString(), "edited");
    assert.equal(h.cloud.at("Agents/T/moved.md")!.content.toString(), "someone else's edit");
    assert.deepEqual(result.outputs[0].placed, { resource: h.cloud.resource(h.cloud.at("Agents/T/reports/2026/brief.md")!), etag: h.cloud.at("Agents/T/reports/2026/brief.md")!.etag });
    assert.deepEqual(h.da.state.finishes.at(-1).outputs, result.outputs, "DA records exactly what happened");
    assert.equal(h.da.tasks.get(task)!.state, "committed_with_siblings");
  } finally { await h.close(); }
});

test("a changed input makes every output a sibling, a deleted one leaves the inputs stale", async () => {
  const h = await harness(cloud => { cloud.put("Agents/T/notes/a.md", "alpha"); cloud.put("Agents/T/notes/b.md", "beta"); });
  try {
    for (const [change, expected] of [["edit", "committed_with_siblings"], ["delete", "stale_inputs"]] as const) {
      const task = randomUUID();
      const { head } = await h.manifest(task);
      const dependencies = head.entries.filter((e: any) => e.kind === "file").map((e: any) => ({ resource: h.da.grant.resource, path: e.path, etag: e.etag }));
      if (change === "edit") h.cloud.bump("Agents/T/notes/a.md", "alpha, edited on a Mac");
      else h.cloud.remove("Agents/T/notes/b.md");
      const staged = await h.stage(task, `output after ${change}`);
      const response = await h.commit(task, [{ path: `out-${change}.md`, mode: "create", baseEtag: null, artifactId: staged.artifactId, sha256: staged.sha256 }], dependencies);
      const result = await response.json();
      assert.equal(result.result, expected, change);
      assert.equal(result.outputs[0].state, "sibling", "never an overwrite or a plain create");
      assert.equal(h.cloud.at(`Agents/T/out-${change}.md`), undefined);
      assert.deepEqual(result.dependencyCheck.changed.map((c: any) => [c.path, c.actual === "absent"]),
        [[change === "edit" ? "notes/a.md" : "notes/b.md", change === "delete"]]);
    }
  } finally { await h.close(); }
});

test("a folder of many files commits: its dependencies are checked here and never sent to DA", async () => {
  const h = await harness(cloud => { for (let n = 0; n < 150; n++) cloud.put(`Agents/T/notes/note-${String(n).padStart(3, "0")}.md`, `note ${n}`); });
  try {
    const task = randomUUID();
    const { head } = await h.manifest(task);
    const dependencies = head.entries.filter((e: any) => e.kind === "file").map((e: any) => ({ resource: h.da.grant.resource, path: e.path, etag: e.etag }));
    assert.equal(dependencies.length, 150);
    assert.ok(JSON.stringify(dependencies).length > 8192, "the list alone is larger than the route's bound");
    h.cloud.bump("Agents/T/notes/note-149.md", "edited on a Mac");
    const staged = await h.stage(task, "summary of 150 notes");
    const response = await h.commit(task, [{ path: "summary.md", mode: "create", baseEtag: null, artifactId: staged.artifactId, sha256: staged.sha256 }], dependencies);
    assert.equal(response.status, 200, await response.clone().text());
    const result = await response.json();
    assert.equal(result.result, "committed_with_siblings", "the broker re-Stat every dependency and found the edit");
    assert.deepEqual(result.dependencyCheck.changed.map((c: any) => c.path), ["notes/note-149.md"]);
    assert.deepEqual(h.da.state.commits.map((c: any) => c.dependencies), [[]], "DA admitted the placements without the list");
    assert.ok(h.da.state.largest <= 8192);
  } finally { await h.close(); }
});

test("a lost upload acknowledgement reconciles exact bytes with no second write", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    await h.manifest(task);
    const staged = await h.stage(task, "brief");
    const puts = h.cloud.state.puts;
    h.cloud.state.loseNextPut = true;
    const result = await (await h.commit(task, [{ path: "brief.md", mode: "create", baseEtag: null, artifactId: staged.artifactId, sha256: staged.sha256 }])).json();
    assert.deepEqual(result.outputs, [{ path: "brief.md", state: "unknown", placed: null, siblingPath: null }]);
    assert.equal(result.result, "unknown");
    assert.equal(h.cloud.state.puts, puts + 1, "exactly one write was attempted");
    assert.equal(h.da.tasks.get(task)!.state, "checking");
    const replay = await (await h.commit(task, [{ path: "brief.md", mode: "create", baseEtag: null, artifactId: staged.artifactId, sha256: staged.sha256 }])).json();
    assert.equal(replay.result, "committed", "the identical commit proves the landed bytes");
    assert.equal(replay.outputs[0].state, "placed");
    assert.equal(h.cloud.state.puts, puts + 1, "and runs nothing");
  } finally { await h.close(); }
});

test("a race between the check and the write still keeps both versions", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    await h.manifest(task);
    const staged = await h.stage(task, "agent brief");
    h.cloud.state.raceNextPut = () => { h.cloud.put("Agents/T/brief.md", "a Mac's brief, synced in between"); };
    const result = await (await h.commit(task, [{ path: "brief.md", mode: "create", baseEtag: null, artifactId: staged.artifactId, sha256: staged.sha256 }])).json();
    assert.equal(result.outputs[0].state, "sibling");
    assert.equal(h.cloud.at("Agents/T/brief.md")!.content.toString(), "a Mac's brief, synced in between");
    assert.equal(h.cloud.at(`Agents/T/${result.outputs[0].siblingPath}`)!.content.toString(), "agent brief");
  } finally { await h.close(); }
});

test("a lost lease stops the next write: the rest is not attempted, and DA still records it", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    await h.manifest(task);
    const one = await h.stage(task, "one"), two = await h.stage(task, "two");
    h.da.state.guards = 0; h.da.state.failGuardAt = 4;
    const result = await (await h.commit(task, [
      { path: "one.md", mode: "create", baseEtag: null, artifactId: one.artifactId, sha256: one.sha256 },
      { path: "two.md", mode: "create", baseEtag: null, artifactId: two.artifactId, sha256: two.sha256 }])).json();
    assert.deepEqual(result.outputs.map((o: any) => o.state), ["placed", "unknown"]);
    assert.equal(result.result, "unknown");
    assert.equal(h.cloud.at("Agents/T/two.md"), undefined);
    assert.equal(h.da.tasks.get(task)!.state, "checking");
  } finally { await h.close(); }
});

test("the transaction manifest is written once to .atum/tasks, and only as DA recorded the commit", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    await h.manifest(task);
    const staged = await h.stage(task, "brief");
    const result = await (await h.commit(task, [{ path: "brief.md", mode: "create", baseEtag: null, artifactId: staged.artifactId, sha256: staged.sha256 }])).json();
    const manifest = { v: 1, taskId: task, owner: OWNER, agent: AGENT, invocationId: task, leaseGeneration: 3,
      workspace: { resource: h.da.grant.resource, label: "/Agents/T" }, inputs: [], inputManifestHash: "9c".repeat(32),
      outputs: [{ path: "brief.md", mode: "create", baseEtag: null, artifact: { sha256: staged.sha256, size: 5, staged: { artifactId: staged.artifactId } },
        state: result.outputs[0].state, placed: result.outputs[0].placed, siblingPath: null }],
      deletionsProposed: [], dependencyCheck: result.dependencyCheck, result: result.result };
    assert.equal(transactionManifest(manifest), true);
    const put = (body: unknown) => fetch(`${h.origin}atum/task-files/executors/${EXECUTOR}/workspace/record`, { method: "PUT",
      headers: { ...h.headers, "content-type": "application/json", "x-atum-workspace-request": Buffer.from(JSON.stringify(h.base(task))).toString("base64url") },
      body: JSON.stringify(body) });
    const lying = await put({ ...manifest, result: "committed_with_siblings" });
    assert.equal(lying.status, 409, "a manifest that misstates the outcome is refused");
    assert.deepEqual(await (await put(manifest)).json(), { recorded: true });
    assert.deepEqual(JSON.parse(h.cloud.at(`Agents/T/.atum/tasks/${task}.json`)!.content.toString()), manifest);
    assert.deepEqual(await (await put(manifest)).json(), { recorded: true }, "the same record again is the same record");
    assert.equal((await put({ ...manifest, deletionsProposed: ["old.md"] })).status, 409, "the record is written once");
    assert.equal((await put({ ...manifest, leaseToken: h.da.lease })).status, 400, "a manifest never carries the lease token");
  } finally { await h.close(); }
});

test("a read is pinned to its version and stays inside the workspace", async () => {
  const h = await harness(cloud => { cloud.put("Agents/T/notes/a.md", "alpha"); cloud.put("Agents/Other/x.md", "outside"); });
  try {
    const task = randomUUID();
    await h.manifest(task);
    const file = h.cloud.at("Agents/T/notes/a.md")!;
    const read = (resource: unknown, etag: string) => h.post("read", { ...h.base(task), operation: "ws_read", resource, etag });
    const byRoot = await read(h.da.grant.resource, file.etag);
    assert.equal(byRoot.status, 200);
    assert.equal(Buffer.from(await byRoot.arrayBuffer()).toString(), "alpha");
    const receipt = JSON.parse(Buffer.from(byRoot.headers.get("x-atum-file-receipt")!, "base64url").toString());
    assert.deepEqual(receipt, { resource: h.cloud.resource(file), path: "notes/a.md", etag: file.etag, size: 5, sha256: hash("alpha") });
    assert.equal((await read(h.cloud.resource(file), file.etag)).status, 200, "by its own resource");
    assert.equal((await read(h.cloud.resource(file), "\"old\"")).status, 412, "a changed version is a conflict");
    assert.equal((await read(h.cloud.resource(h.cloud.at("Agents/Other/x.md")!), h.cloud.at("Agents/Other/x.md")!.etag)).status, 404,
      "a file outside the workspace is not found");
  } finally { await h.close(); }
});

test("the routes take only the controller's credential and exact requests", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    const body = { ...h.base(task), operation: "ws_manifest" };
    const url = `${h.origin}atum/task-files/executors/${EXECUTOR}/workspace/manifest`;
    const call = (headers: Record<string, string>, method = "POST", payload: unknown = body) =>
      fetch(url, { method, headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(payload) });
    assert.equal((await call({ authorization: "Bearer short", "x-atum-controller": CONTROLLER })).status, 403);
    assert.equal((await call({ ...h.headers, cookie: "session=1" })).status, 403);
    assert.equal((await call(h.headers, "PUT")).status, 400);
    assert.equal((await call(h.headers, "POST", { ...body, executorId: randomUUID() })).status, 400, "the body names the route's executor");
    assert.equal((await call(h.headers, "POST", { ...body, agentPrincipal: AGENT })).status, 400);
    assert.deepEqual(h.da.state.calls, [], "nothing reached DA");
    h.da.state.live = false;
    const stale = await call(h.headers);
    assert.equal(stale.status, 403);
    assert.deepEqual(await stale.json(), { error: "matrix_403", details: { reason: "stale_term" } });
    assert.equal(h.cloud.state.calls.length, 0, "and nothing reached CS3");
  } finally { await h.close(); }
});

test('30 MB JSON replacement uses bounded allocations in an isolated broker and reconciles a lost PUT', async t => {
  const h = await harness();
  const child = fork(new URL('./workspace-broker-child.ts', import.meta.url), [], {
    execArgv: ['--experimental-strip-types', '--expose-gc', '--max-old-space-size=48'], stdio: ['ignore', 'ignore', 'inherit', 'ipc']
  });
  const message = async (input: unknown) => { const next = once(child, 'message'); child.send(input); return (await next)[0] as any; };
  try {
    const { origin } = await message({ config: h.config });
    const base = Buffer.from('{"title":"base","data":"' + 'x'.repeat(30_036_428 - 26) + '"}');
    // Synthetic JSON is generated here, never committed or written to disk.
    h.cloud.put('Agents/T/person.json', base);
    const task = randomUUID(), hydrated = await h.manifest(task);
    const entry = hydrated.head.entries.find((item: any) => item.path === 'person.json');
    const edited = Buffer.from('{"title":"edit","data":"' + 'y'.repeat(30_036_386 - 26) + '"}');
    const staged = await h.stage(task, edited);
    const request = { ...h.base(task), operation: 'ws_commit', inputManifestHash: '9c'.repeat(32),
      dependencies: [{ resource: h.da.grant.resource, path: entry.path, etag: entry.etag }],
      placements: [{ path: entry.path, mode: 'replace', baseEtag: entry.etag, artifactId: staged.artifactId, sha256: staged.sha256 }] };
    const { baseline } = await message({ reset: true });
    const commit = async () => (await fetch(`${origin}atum/task-files/executors/${EXECUTOR}/workspace/commit`, {
      method: 'POST', headers: { ...h.headers, 'content-type': 'application/json' }, body: JSON.stringify(request)
    })).json();
    const puts = h.cloud.state.puts;
    h.cloud.state.loseNextPut = true;
    assert.equal((await commit()).result, 'unknown');
    assert.equal((await commit()).result, 'committed');
    assert.equal(h.cloud.state.puts, puts + 1);
    assert.equal(hash(h.cloud.at('Agents/T/person.json')!.content), staged.sha256);
    const { peak, largestAllocation, rss, retained } = await message({ measure: true });
    t.diagnostic(`broker peak arrayBuffers delta=${peak - baseline} bytes; retained after GC=${retained - baseline} bytes; peak RSS=${rss} KiB; heap capped at 48 MiB; largest Buffer allocation=${largestAllocation}`);
    assert.ok(largestAllocation < 1024 * 1024, 'no artifact-sized download buffer');
    // Per-chunk copies made by Node's HTTP parser are short-lived garbage; what must not happen is
    // retaining the payload. The container limit is 320 MiB (deploy/drive/production/compose.yaml).
    assert.ok(retained - baseline < 8 * 1024 * 1024, 'no payload retained after the commit');
    assert.ok(rss < 256 * 1024, 'isolated broker peak RSS stays well under the 320 MiB container limit');
  } finally { child.kill('SIGKILL'); await h.close(); }
});


test('a failed readback stays pending; replay proves bytes without another write', async () => {
  const h = await harness();
  try {
    const task = randomUUID(); await h.manifest(task);
    const staged = await h.stage(task, 'edited');
    const intent = [{ path: 'timeout.json', mode: 'create', baseEtag: null, artifactId: staged.artifactId, sha256: staged.sha256 }];
    h.cloud.state.loseNextPut = true;
    await (await h.commit(task, intent)).json();
    const puts = h.cloud.state.puts;
    h.cloud.state.failNextDownload = true;
    assert.equal((await (await h.commit(task, intent)).json()).result, 'unknown');
    assert.equal(h.da.tasks.get(task)!.state, 'checking');
    assert.equal((await (await h.commit(task, intent)).json()).result, 'committed');
    assert.equal(h.cloud.state.puts, puts);
  } finally { await h.close(); }
});
