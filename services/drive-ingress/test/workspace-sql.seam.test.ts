import { fork, type ChildProcess } from "node:child_process";
import { once } from "node:events";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import test from "node:test";
import { taskFileBroker } from "../src/task-file-broker.ts";
import { fakeOpenCloud } from "./fake-opencloud.ts";

// The real authority path for workspace transactions: the broker's requests through the Shell's
// actual controller route (matrix-cloud-controller.ts with WS-5's validator) into the real SQL
// (supabase/migrations/0178) of a disposable canonical replay, with private CS3 from
// fake-opencloud.ts. Runs only against a cluster the native runner created
// (scripts/test-cloud-native.sh's ATUM_TASK_FILE_TEST_PORT, plus ATUM_WORKSPACE_TEST_DATABASE).

const port = process.env.ATUM_TASK_FILE_TEST_PORT, database = process.env.ATUM_WORKSPACE_TEST_DATABASE;
const hash = (bytes: Buffer | string) => createHash("sha256").update(bytes).digest("hex");
const CONTROLLER = "16100000-0000-4000-8000-000000000001", ISSUER = "https://authority.test/";

test("broker, route and SQL agree on a workspace transaction end to end", { skip: !port || !database }, async () => {
  assert.match(port!, /^[0-9]{1,5}$/); assert.match(database!, /^[a-z_]{1,40}$/);
  const pg = process.env.ATUM_TASK_FILE_PSQL ?? "/opt/homebrew/opt/postgresql@17/bin/psql";
  const psql = (input: string) => execFileSync(pg, ["-X", "-q", "-At", "-h", "127.0.0.1", "-p", port!, "-d", database!, "-v", "ON_ERROR_STOP=1"],
    { input, encoding: "utf8", maxBuffer: 16 * 1024 * 1024, stdio: ["pipe", "pipe", "pipe"] });
  // Refuse before writing fixtures unless the runner created this disposable cluster.
  assert.equal(psql("select current_setting('atum.cloud_native_test',true);").trim(), "true");
  const seed = readFileSync(new URL("../../../scripts/cloud-file-test-fixture.sql", import.meta.url), "utf8");
  const facts = JSON.parse(psql("begin; select set_config('f.cs3_owner','owner',true); select set_config('f.personal_space','storage$personal',true);\n" + seed +
    "\nupdate atum.assistants set display_name='Cedar' where principal=current_setting('f.agent')::uuid; select jsonb_build_object('owner',current_setting('f.owner'),'agent',current_setting('f.agent'),'executor',current_setting('f.executor'),"
    + "'lease',(select r->>'leaseToken' from fl),'grant',atum.cloud_workspace_grant_request(current_setting('f.owner')::uuid,"
    + "jsonb_build_object('agentPrincipal',current_setting('f.agent')))); commit;").trim().split("\n").at(-1)!);
  // The route authenticates the bearer by its digest, and reads MAS user names as MAS mints them.
  psql(`update atum_private.cloud_controller_credentials set digest='${hash("c".repeat(43))}' where controller='${CONTROLLER}';`
    + `update atum.matrix_agents set mas_user='FILEAGENT' where principal='${facts.agent}';`);
  const literal = (value: unknown) => typeof value === "string" ? `'${value.replaceAll("'", "''")}'` : `'${JSON.stringify(value).replaceAll("'", "''")}'::jsonb`;
  // The Shell's PostgREST adapter, as matrix-domain-server.ts composes it: service role, atum schema,
  // and SQL errors mapped by domainRpcError (cloud functions keep their contract reasons).
  const directSql = process.env.ATUM_WORKSPACE_SQL_DIRECT === 'true';
  const domainRpcError = directSql ? (_name: string, error: unknown) => error : (await import("../../../apps/shell/src/lib/domain-rpc-error.ts")).domainRpcError;
  const rpc = async (name: string, args: Record<string, unknown>) => {
    const named = Object.entries(args).map(([key, value]) => `${key} => ${literal(value)}`).join(",");
    try { return JSON.parse(psql(`set role service_role; select to_jsonb(atum.${name}(${named}));`).trim() || "null"); }
    catch (error) {
      const stderr = String((error as { stderr?: string }).stderr ?? "");
      throw domainRpcError(name, { message: /ERROR:\s+(.+)/.exec(stderr)?.[1]?.trim() ?? null, details: /DETAIL:\s+(.+)/.exec(stderr)?.[1]?.trim() ?? null });
    }
  };
  const mas = { introspect: async () => null, agentUser: async () => ({ id: "", matrixUser: "" }), userStatus: async () => "active" as const, session: async () => null };
  // Direct mode is a separate SQL/broker proof when the shared Shell dependency tree is absent.
  // The default mode still exercises the full Shell route, and must pass at assembly.
  const route = directSql ? async (request: Request) => {
    const input = await request.json();
    return Response.json(await rpc('cloud_controller_file_operation', { p_controller: CONTROLLER,
      p_credential_digest: hash('c'.repeat(43)), p_executor: facts.executor, p_input: input }));
  } : (await import("../../../apps/shell/src/lib/matrix-cloud-controller.ts")).matrixCloudController({ issuer: ISSUER }, mas as never, rpc, () => true);
  let crash: "admission" | "finish" | undefined, child: ChildProcess | undefined;
  const da: Server = createServer(async (request, response) => {
    const chunks: Buffer[] = []; for await (const chunk of request) chunks.push(Buffer.from(chunk));
    const input = JSON.parse(Buffer.concat(chunks).toString());
    if (crash === "finish" && input.operation === "ws_place" && input.step === "finish") {
      crash = undefined; child!.kill('SIGKILL'); response.destroy(); return;
    }
    const url = new URL(request.url!, "http://da.test");
    const answer = await route(new Request(url, { method: request.method!, headers: request.headers as Record<string, string>,
      body: chunks.length ? Buffer.concat(chunks) : null }), url.pathname.replace("/api/matrix/v1/cloud/controller/", "").split("/"));
    if (crash === "admission" && input.operation === "ws_commit") {
      crash = undefined; child!.kill('SIGKILL'); response.destroy(); return;
    }
    response.writeHead(answer.status, { "content-type": "application/json" }); response.end(Buffer.from(await answer.arrayBuffer()));
  });
  const cloud = await fakeOpenCloud({ storage: "storage", space: "personal", userId: "owner" });
  const listen = async (server: Server) => { await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve)); return `http://127.0.0.1:${(server.address() as { port: number }).port}/`; };
  const config = { platformUrl: await listen(da), allowInsecureTransport: true, privateFiles: cloud.config };
  const broker = createServer(taskFileBroker(config));
  const origin = await listen(broker);
  const headers = { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": CONTROLLER };
  const base = (taskId: string) => ({ executorId: facts.executor, leaseToken: facts.lease, grantId: facts.grant.grantId, taskId });
  const url = (action: string) => `${origin}atum/task-files/executors/${facts.executor}/workspace/${action}`;
  const post = (action: string, body: unknown) => fetch(url(action), { method: "POST", headers: { ...headers, "content-type": "application/json" }, body: JSON.stringify(body) });
  try {
    assert.equal(facts.grant.label, "/Agents/Cedar");
    cloud.put("Agents/Cedar/notes/a.md", "alpha");
    // The first manifest makes nothing new here: the folder exists, and DA activates the grant.
    const task = randomUUID();
    const manifestAnswer = await post("manifest", { ...base(task), operation: "ws_manifest" });
    assert.equal(manifestAnswer.status, 200, await manifestAnswer.clone().text());
    const listed = Buffer.from(await manifestAnswer.arrayBuffer());
    const head = JSON.parse(listed.subarray(0, listed.indexOf(10)).toString());
    assert.deepEqual(head.entries.map((e: { path: string }) => e.path), ["notes", "notes/a.md"]);
    const folder = cloud.resource(cloud.at("Agents/Cedar")!);
    assert.equal(psql(`select state||' '||(workspace_resource->>'opaque') from atum_private.cloud_workspace_grants where grant_id='${facts.grant.grantId}';`).trim(),
      `active ${folder.opaque}`);
    const bytes = Buffer.from("brief from the cloud"), artifactId = randomUUID();
    const stage = await fetch(url("stage"), { method: "PUT", headers: { ...headers, "content-type": "application/octet-stream",
      "x-atum-workspace-request": Buffer.from(JSON.stringify({ ...base(task), operation: "ws_stage", artifactId, sha256: hash(bytes), size: bytes.length })).toString("base64url") },
      body: bytes });
    assert.deepEqual(await stage.json(), { artifactId, staged: true });
    const file = head.entries.find((e: { path: string }) => e.path === "notes/a.md");
    const commitBody = { ...base(task), operation: "ws_commit", inputManifestHash: "9c".repeat(32),
      dependencies: [{ resource: folder, path: "notes/a.md", etag: file.etag }],
      placements: [{ path: "brief.md", mode: "create", baseEtag: null, artifactId, sha256: hash(bytes) }] };
    const result = await (await post("commit", commitBody)).json();
    assert.equal(result.result, "committed");
    assert.equal(cloud.at("Agents/Cedar/brief.md")!.content.toString(), "brief from the cloud");
    assert.equal(psql(`select state from atum_private.cloud_workspace_tasks where task_id='${task}';`).trim(), "committed");
    const puts = cloud.state.puts;
    assert.deepEqual(await (await post("commit", commitBody)).json(), result, "SQL answers the identical commit with its record");
    assert.equal(cloud.state.puts, puts, "and the broker writes nothing");
    for (const boundary of ['admission', 'finish', 'concurrent'] as const) {
      const recoveryTask = randomUUID();
      await (await post('manifest', { ...base(recoveryTask), operation: 'ws_manifest' })).arrayBuffer();
      const large = Buffer.from('{"title":"edited","data":"' + 'x'.repeat(30_036_386 - 28) + '"}');
      cloud.put(`Agents/Cedar/${boundary}.json`, Buffer.from('{"title":"base","data":"' + 'b'.repeat(30_036_428 - 26) + '"}'));
      const baseEtag = cloud.at(`Agents/Cedar/${boundary}.json`)!.etag;
      const artifactId = randomUUID();
      const stageRequest = { ...base(recoveryTask), operation: 'ws_stage', artifactId, sha256: hash(large), size: large.length };
      assert.equal((await (await fetch(url('stage'), { method: 'PUT', headers: { ...headers, 'content-type': 'application/octet-stream',
        'x-atum-workspace-request': Buffer.from(JSON.stringify(stageRequest)).toString('base64url') }, body: large })).json()).staged, true);
      const intent = { ...base(recoveryTask), operation: 'ws_commit', inputManifestHash: 'ab'.repeat(32), dependencies: [],
        placements: [{ path: `${boundary}.json`, mode: 'replace', baseEtag, artifactId, sha256: hash(large) }] };
      const start = async () => {
        child = fork(new URL('./workspace-broker-child.ts', import.meta.url), [], { execArgv: ['--experimental-strip-types'], stdio: ['ignore','ignore','inherit','ipc'] });
        const ready = once(child, 'message'); child.send({ config });
        return ((await ready)[0] as any).origin as string;
      };
      const send = (origin: string) => fetch(`${origin}atum/task-files/executors/${facts.executor}/workspace/commit`, {
        method: 'POST', headers: { ...headers, 'content-type': 'application/json' }, body: JSON.stringify(intent) });
      const before = cloud.state.puts;
      crash = boundary === 'concurrent' ? 'admission' : boundary;
      await assert.rejects(send(await start()));
      assert.equal(psql(`select state from atum_private.cloud_workspace_tasks where task_id='${recoveryTask}';`).trim(), 'checking');
      const afterCrash = cloud.state.puts;
      assert.equal(afterCrash, before + (boundary === 'finish' ? 1 : 0));
      const oldAdmission = psql(`select commit_admission from atum_private.cloud_workspace_tasks where task_id='${recoveryTask}';`).trim();
      if (boundary === 'concurrent') cloud.bump(`Agents/Cedar/${boundary}.json`, 'a concurrent edit');
      if (boundary === 'admission') {
        psql(`update atum_private.matrix_executor_leases set token=gen_random_uuid() where agent='${facts.agent}';`);
        facts.lease = psql(`select token::text from atum_private.matrix_executor_leases where agent='${facts.agent}';`).trim();
        intent.leaseToken = facts.lease;
      }
      const restarted = await start();
      assert.equal((await send(restarted)).status, 503, 'cooldown fences an old in-flight writer');
      // Advance only the disposable fixture's cooldown, never wait four minutes in the suite.
      psql(`update atum_private.cloud_workspace_tasks set recovery_after=clock_timestamp()-interval '1 second' where task_id='${recoveryTask}';`);
      const recovered = await (await send(restarted)).json();
      assert.equal(recovered.result, boundary === 'concurrent' ? 'committed_with_siblings' : 'committed');
      assert.equal(cloud.state.puts, before + 1, 'exactly one placement across the crash');
      assert.equal(hash(cloud.at(`Agents/Cedar/${recovered.outputs[0].siblingPath ?? `${boundary}.json`}`)!.content), hash(large));
      if (boundary === 'concurrent') assert.equal(cloud.at('Agents/Cedar/concurrent.json')!.content.toString(), 'a concurrent edit');
      const oldGuard = await rpc('cloud_controller_file_operation', { p_controller: CONTROLLER, p_credential_digest: hash('c'.repeat(43)),
        p_executor: facts.executor, p_input: { ...base(recoveryTask), operation: 'ws_place', step: 'guard', admissionId: oldAdmission } });
      assert.equal(oldGuard.state, 'denied', 'old writer admission is fenced');
      assert.equal(psql(`select state from atum_private.cloud_workspace_tasks where task_id='${recoveryTask}';`).trim(), boundary === 'concurrent' ? 'committed_with_siblings' : 'committed');
      child!.kill('SIGKILL'); child = undefined;
    }
    // Recovery spans the real broker, route and SQL while touching no Drive bytes.
    const openTask = randomUUID(), stagedTask = randomUUID();
    for (const id of [openTask, stagedTask]) {
      const manifest = await post("manifest", { ...base(id), operation: "ws_manifest" });
      assert.equal(manifest.status, 200); await manifest.arrayBuffer();
    }
    const artifact = randomUUID(), stagedBytes = Buffer.from("orphaned stage");
    const stagedRequest = { ...base(stagedTask), operation: "ws_stage", artifactId: artifact, sha256: hash(stagedBytes), size: stagedBytes.length };
    assert.equal((await fetch(url("stage"), { method: "PUT", headers: { ...headers, "content-type": "application/octet-stream",
      "x-atum-workspace-request": Buffer.from(JSON.stringify(stagedRequest)).toString("base64url") }, body: stagedBytes })).status, 200);
    const putsBeforeRecovery = cloud.state.puts;
    // A new lease term: the old token can neither open nor write.
    psql(`update atum_private.matrix_executor_leases set token=gen_random_uuid() where agent='${facts.agent}';`);
    const stale = await post("manifest", { ...base(randomUUID()), operation: "ws_manifest" });
    assert.equal(stale.status, 403);
    assert.deepEqual(await stale.json(), { error: "matrix_403", details: { reason: "stale_term" } });
    assert.equal((await post("abandon", { ...base(openTask), operation: "ws_abandon" })).status, 403, "the old token cannot recover");
    const newLease = psql(`select token::text from atum_private.matrix_executor_leases where agent='${facts.agent}';`).trim();
    for (const taskId of [openTask, stagedTask, openTask]) {
      const answer = await post("abandon", { ...base(taskId), operation: "ws_abandon", leaseToken: newLease });
      assert.equal(answer.status, 200, await answer.clone().text());
      assert.deepEqual(await answer.json(), { state: "abandoned" });
    }
    assert.equal((await post("abandon", { ...base(task), operation: "ws_abandon", leaseToken: newLease })).status, 409, "a committed task remains terminal");
    assert.equal(cloud.state.puts, putsBeforeRecovery, "abandon performs no Drive writes");
  } finally {
    child?.kill('SIGKILL');
    broker.closeAllConnections(); da.closeAllConnections();
    await new Promise<void>(resolve => broker.close(() => resolve()));
    await new Promise<void>(resolve => da.close(() => resolve()));
    await cloud.close();
  }
});
