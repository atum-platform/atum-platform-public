import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { createServer, type Server } from "node:http";
import test from "node:test";
import { taskFileBroker } from "../src/task-file-broker.ts";
import { HOST_BRIDGE_HEADER, HOST_BRIDGE_VERSION } from "../src/workspace-broker.ts";
import { commitResponse } from "../src/workspace-contract.ts";
import { fakeOpenCloud, SUBJECT } from "./fake-opencloud.ts";

// A Hermes host's workspace steps end to end over real HTTP: the host's headers and host-form body in,
// forwarded unchanged to a fake of the Shell's /cloud/host/files route (which answers as 0473 does),
// private CS3 through fake-opencloud.ts. The controller path keeps its own seam (workspace.seam.test.ts).

const hash = (bytes: Buffer | string) => createHash("sha256").update(bytes).digest("hex");
const OWNER = randomUUID(), AGENT = randomUUID(), COMPUTER = randomUUID(), INCARNATION = randomUUID();
const HOST_BEARER = `Bearer ${"h".repeat(24)}`, RUNTIME = "r".repeat(40), PROCESS = "ab".repeat(32), GENERATION = 4;
const hostHeaders = { authorization: HOST_BEARER, "x-atum-computer": COMPUTER, "x-atum-incarnation": INCARNATION,
  "x-atum-runtime-credential": RUNTIME, [HOST_BRIDGE_HEADER]: HOST_BRIDGE_VERSION };

interface Task { state: string; admission?: string; result?: any; placements?: any[]; request?: string; inputManifestHash?: string }
function fakeShell(cloud: Awaited<ReturnType<typeof fakeOpenCloud>>) {
  const grant = { grantId: randomUUID(), state: "pending", resource: null as any, label: "/Agents/T" };
  const tasks = new Map<string, Task>(), artifacts = new Map<string, Map<string, { sha256: string; size: number }>>();
  const state = { calls: [] as any[], headers: [] as Record<string, unknown>[], urls: [] as string[], bridge: true, wrongOwner: false, status: 0 };
  const authorization = (taskId: string) => ({ principal: state.wrongOwner ? randomUUID() : OWNER, agent: AGENT, userId: cloud.userId, username: SUBJECT,
    personalSpaceId: `${cloud.storage}$${cloud.space}`, grantId: grant.grantId, workspace: { resource: grant.resource, label: grant.label },
    taskId, leaseGeneration: GENERATION, invocationId: null });
  const denied = (reason: string) => ({ state: "denied", reason });
  const answer = (input: any): unknown => {
    const label = input.operation === "ws_place" ? `ws_place:${input.step}` : input.operation;
    state.calls.push(input);
    // Every step names the process, never a lease: the identity DA binds the term to.
    if (input.leaseToken !== undefined || input.processCredentialId !== PROCESS || input.owner !== OWNER || input.agent !== AGENT
      || input.generation !== GENERATION || input.executorId !== AGENT || typeof input.operationId !== "string") return denied("stale_term");
    const task = tasks.get(input.taskId);
    if (label === "ws_manifest") { if (!task) tasks.set(input.taskId, { state: "open" }); return { state: "active", authorization: authorization(input.taskId) }; }
    if (!task) return denied("not_found");
    switch (label) {
      case "ws_place:activate": grant.state = "active"; grant.resource = input.resource; return { state: "active", authorization: authorization(input.taskId) };
      case "ws_stage": {
        const staged = artifacts.get(input.taskId) ?? new Map(); staged.set(input.artifactId, { sha256: input.sha256, size: input.size });
        artifacts.set(input.taskId, staged); task.state = "staged";
        return { state: "active", authorization: authorization(input.taskId), artifactId: input.artifactId };
      }
      case "ws_commit": {
        const staged = artifacts.get(input.taskId) ?? new Map();
        Object.assign(task, { state: "checking", admission: randomUUID(), placements: input.placements, inputManifestHash: input.inputManifestHash });
        return { state: "active", authorization: authorization(input.taskId), admissionId: task.admission,
          artifacts: input.placements.map((p: any) => ({ artifactId: p.artifactId, ...staged.get(p.artifactId) })) };
      }
      case "ws_place:guard": return task.admission === input.admissionId ? { state: "active", authorization: authorization(input.taskId) } : denied("conflict");
      case "ws_place:finish": task.state = input.result.result; task.result = input.result; return { state: "recorded" };
      case "ws_place:record": return { state: "active", authorization: authorization(input.taskId) };
    }
    return denied("conflict");
  };
  const server: Server = createServer(async (request, response) => {
    state.urls.push(request.url ?? ""); state.headers.push({ ...request.headers });
    const chunks: Buffer[] = []; for await (const chunk of request) chunks.push(Buffer.from(chunk));
    const reply = state.status ? { status: state.status, body: { state: "refused" } } : { status: 200, body: answer(JSON.parse(Buffer.concat(chunks).toString())) };
    response.writeHead(reply.status, { "content-type": "application/json", ...(state.bridge ? { [HOST_BRIDGE_HEADER]: HOST_BRIDGE_VERSION } : {}) });
    response.end(JSON.stringify(reply.body));
  });
  return { grant, tasks, state, server };
}
async function listen(server: Server) {
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  return `http://127.0.0.1:${(server.address() as { port: number }).port}/`;
}
async function harness() {
  const cloud = await fakeOpenCloud(); const shell = fakeShell(cloud);
  const broker = createServer(taskFileBroker({ platformUrl: await listen(shell.server), allowInsecureTransport: true, privateFiles: cloud.config }));
  const origin = await listen(broker);
  const url = (action: string, executor = AGENT) => `${origin}atum/task-files/executors/${executor}/workspace/${action}`;
  const base = (taskId: string, extra: Record<string, unknown> = {}) => ({ executorId: AGENT, grantId: shell.grant.grantId, taskId,
    processCredentialId: PROCESS, operationId: "op-1", owner: OWNER, agent: AGENT, generation: GENERATION, ...extra });
  const post = (action: string, body: unknown, headers: Record<string, string> = hostHeaders, executor = AGENT) =>
    fetch(url(action, executor), { method: "POST", headers: { ...headers, "content-type": "application/json" }, body: JSON.stringify(body) });
  const stage = (taskId: string, content: string, headers: Record<string, string> = hostHeaders, extra: Record<string, unknown> = {}) => {
    const bytes = Buffer.from(content), artifactId = randomUUID();
    const request = { ...base(taskId), operation: "ws_stage", artifactId, sha256: hash(bytes), size: bytes.length, ...extra };
    return fetch(url("stage"), { method: "PUT", headers: { ...headers, "content-type": "application/octet-stream",
      "x-atum-workspace-request": Buffer.from(JSON.stringify(request)).toString("base64url") }, body: bytes }).then(response => ({ response, artifactId, sha256: hash(bytes) }));
  };
  const close = async () => {
    await new Promise<void>(resolve => broker.close(() => resolve()));
    await new Promise<void>(resolve => shell.server.close(() => resolve()));
    await cloud.close();
  };
  return { cloud, shell, post, stage, base, url, close };
}

test("a Hermes host's manifest, stage, commit and record run through the Shell host route, naming the process at every step", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    const manifest = await h.post("manifest", { ...h.base(task), operation: "ws_manifest" });
    assert.equal(manifest.status, 200, await manifest.clone().text());
    assert.ok(h.cloud.at("Agents/T"), "the broker made the agent's folder under the host's authority");
    assert.equal(h.shell.grant.state, "active");
    const staged = await h.stage(task, "host brief");
    assert.equal(staged.response.status, 200);
    const commit = await h.post("commit", { ...h.base(task), operation: "ws_commit", inputManifestHash: "9c".repeat(32), dependencies: [],
      placements: [{ path: "brief.md", mode: "create", baseEtag: null, artifactId: staged.artifactId, sha256: staged.sha256 }] });
    assert.equal(commit.status, 200);
    const result = await commit.json();
    assert.equal(commitResponse(result), true);
    assert.equal(result.result, "committed");
    assert.equal(h.cloud.at("Agents/T/brief.md")!.content.toString(), "host brief");
    const record = await fetch(h.url("record"), { method: "PUT", headers: { ...hostHeaders, "content-type": "application/json",
      "x-atum-workspace-request": Buffer.from(JSON.stringify({ executorId: AGENT, grantId: h.shell.grant.grantId, taskId: task, processCredentialId: PROCESS,
        operationId: "op-1", owner: OWNER, agent: AGENT, generation: GENERATION })).toString("base64url") },
      body: JSON.stringify(transactionManifest(task, h.shell.grant, staged, 10, result)) });
    assert.equal(record.status, 200, await record.clone().text());
    assert.deepEqual(await record.json(), { recorded: true });
    // Every call carried the host form and none a lease; every request reached only the host route with the host's headers.
    assert.ok(h.shell.state.calls.length >= 8);
    for (const call of h.shell.state.calls) {
      assert.equal(call.leaseToken, undefined);
      assert.deepEqual([call.processCredentialId, call.owner, call.agent, call.generation], [PROCESS, OWNER, AGENT, GENERATION]);
    }
    assert.deepEqual(new Set(h.shell.state.urls), new Set(["/api/matrix/v1/cloud/host/files"]));
    for (const headers of h.shell.state.headers) {
      assert.equal(headers.authorization, HOST_BEARER);
      assert.equal(headers["x-atum-runtime-credential"], RUNTIME);
      assert.equal(headers["x-atum-computer"], COMPUTER);
      assert.equal(headers["x-atum-incarnation"], INCARNATION);
      assert.equal(headers[HOST_BRIDGE_HEADER], HOST_BRIDGE_VERSION);
      assert.equal(headers["x-atum-controller"], undefined);
    }
  } finally { await h.close(); }
});

function transactionManifest(task: string, grant: any, staged: { artifactId: string; sha256: string }, size: number, result: any) {
  return { v: 1, taskId: task, owner: OWNER, agent: AGENT, invocationId: task, leaseGeneration: GENERATION,
    workspace: { resource: grant.resource, label: grant.label }, inputs: [], inputManifestHash: "9c".repeat(32),
    outputs: [{ path: "brief.md", mode: "create", baseEtag: null, artifact: { sha256: staged.sha256, size, staged: { artifactId: staged.artifactId } },
      state: result.outputs[0].state, placed: result.outputs[0].placed, siblingPath: null }],
    deletionsProposed: [], dependencyCheck: result.dependencyCheck, result: result.result };
}

test("controller and host headers are never mixed, and a request is refused before DA is asked", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    const manifest = { ...h.base(task), operation: "ws_manifest" };
    const mixed: Array<Record<string, string>> = [{ ...hostHeaders, "x-atum-controller": randomUUID() },
      { ...hostHeaders, authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": randomUUID() },
      { "x-atum-controller": randomUUID(), authorization: `Bearer ${"c".repeat(43)}`, "x-atum-runtime-credential": RUNTIME },
      { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": randomUUID(), "x-atum-computer": COMPUTER }];
    for (const headers of mixed) {
      const response = await h.post("manifest", manifest, headers);
      assert.equal(response.status, 403, JSON.stringify(Object.keys(headers)));
    }
    const incomplete: Array<Record<string, string>> = [{ ...hostHeaders, [HOST_BRIDGE_HEADER]: "wrong" }, (({ "x-atum-computer": _, ...rest }) => rest)(hostHeaders),
      (({ "x-atum-incarnation": _, ...rest }) => rest)(hostHeaders), { ...hostHeaders, "x-atum-runtime-credential": "bad credential" },
      { ...hostHeaders, authorization: "Basic abc" }, { ...hostHeaders, cookie: "a=b" }, { ...hostHeaders, origin: "https://evil.test" },
      { ...hostHeaders, "x-atum-principal": OWNER }, { ...hostHeaders, "x-atum-computer": "not-a-uuid" }];
    for (const headers of incomplete) assert.equal((await h.post("manifest", manifest, headers)).status, 403);
    assert.deepEqual(h.shell.state.calls, [], "no refused request reached DA");
  } finally { await h.close(); }
});

test("a host step names its process and its own agent; a lease token, a missing or foreign field, or the controller form is invalid", async () => {
  const h = await harness();
  try {
    const task = randomUUID();
    const manifest = { ...h.base(task), operation: "ws_manifest" };
    const bad: Array<[string, Record<string, unknown>]> = [
      ["lease token", { ...manifest, leaseToken: randomUUID() }], ["other executor", { ...manifest, executorId: randomUUID() }],
      ["other agent", { ...manifest, agent: randomUUID() }], ["process id", { ...manifest, processCredentialId: "x" }],
      ["generation 0", { ...manifest, generation: 0 }], ["empty operation", { ...manifest, operationId: "" }],
      ["extra field", { ...manifest, note: "x" }]];
    for (const [name, body] of bad) assert.equal((await h.post("manifest", body)).status, 400, name);
    const missing = { ...manifest } as Record<string, unknown>; delete missing.owner;
    assert.equal((await h.post("manifest", missing)).status, 400, "owner missing");
    const controllerForm = { executorId: AGENT, operation: "ws_manifest", leaseToken: randomUUID(), grantId: h.shell.grant.grantId, taskId: task };
    assert.equal((await h.post("manifest", controllerForm)).status, 400, "a lease-token form is not a host step");
    assert.equal((await h.post("manifest", manifest, hostHeaders, randomUUID())).status, 400, "the route's executor is the agent");
    assert.equal((await h.stage(task, "x", hostHeaders, { leaseToken: randomUUID() })).response.status, 400, "stage: a lease token");
    assert.deepEqual(h.shell.state.calls, [], "none of these reached DA");
    // A well-formed step for another owner reaches DA, which refuses it: the Shell, not this broker, knows the bearer's owner.
    assert.equal((await h.stage(task, "x", hostHeaders, { owner: randomUUID() })).response.status, 403);
  } finally { await h.close(); }
});

test("an answer that is not the Shell's, a refusal, or an authorization for another owner stops the step", async () => {
  const h = await harness();
  try {
    const task = randomUUID(), body = { ...h.base(task), operation: "ws_manifest" };
    h.shell.state.bridge = false;
    assert.equal((await h.post("manifest", body)).status, 503, "an answer without the bridge contract is unknown");
    h.shell.state.bridge = true; h.shell.state.status = 403;
    const refused = await h.post("manifest", body);
    assert.equal(refused.status, 403);
    assert.deepEqual(await refused.json(), { error: "matrix_403", details: { reason: "not_eligible" } });
    h.shell.state.status = 0; h.shell.state.wrongOwner = true;
    assert.equal((await h.post("manifest", body)).status, 503, "DA's authorization must be for the claimed owner");
    assert.equal(h.cloud.at("Agents/T"), undefined, "nothing was created in Drive");
  } finally { await h.close(); }
});
