import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";

/**
 * spec/agent-routines/v1.3 `import` fixtures through the real controller handler: an accepted request reaches
 * cloud_controller_agent_routine_import unchanged (and never the single-routine command RPC), a rejected one never
 * reaches any RPC, and the answer must account for every draft sent exactly once or it is a 503. Reads fixtures, never source.
 */
const pack = new URL("../../../../spec/agent-routines/v1.3/", import.meta.url);
const read = (file: string): Record<string, any> => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message: string; expect: string }> };
const importFixtures = (message: string, expect: string) => contract.fixtures
  .filter(item => item.message === message && item.expect === expect && item.file.includes("agent-command-import"))
  .map(item => ({ file: item.file, body: read(item.file) }));

const controller = "22800000-0000-4000-8000-000000000001";
const executor = "22800000-0000-4000-8000-000000000002";
const owner = "22800000-0000-4000-8000-000000000003";
const agent = "22800000-0000-4000-8000-000000000004";
const issuer = "https://mas.test/";
const token = "r".repeat(43);
const path = ["executors", executor, "routines", "commands"];

const request = (body: unknown) => new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/routines/commands`, {
  method: "POST",
  headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller, "content-type": "application/json" },
  body: JSON.stringify(body),
});

function fixture(result: unknown) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "cloud_controller_mas_binding") return { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent,
      masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" };
    if (name === "cloud_controller_agent_routine_import") return result;
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("unused"); }, agentUser: async () => { throw new Error("unused"); },
    session: async () => { throw new Error("unused"); }, userStatus: async () => "active",
  };
  return { calls, handle: matrixCloudController({ issuer }, mas, rpc, () => true, () => true) };
}
const authorityCalls = (calls: Array<{ name: string }>) => calls.filter(call => call.name.startsWith("cloud_controller_agent_routine"));
const goodRequest = () => read("fixtures/agent-command-import.request.json");
const goodResult = () => read("fixtures/agent-command-import.response.json");

test("the import fixture reaches the import RPC unchanged with the executor binding, and the answer is served byte for byte", async () => {
  const f = fixture(goodResult());
  const response = await f.handle(request(goodRequest()), path);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), goodResult());
  assert.deepEqual(authorityCalls(f.calls), [{ name: "cloud_controller_agent_routine_import", args: {
    p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token), p_input: goodRequest() } }]);
});

test("every accepted import answer for its request is served: all-skipped, stale generation, request conflict, unavailable", async () => {
  const answers = importFixtures("agent-routine.command-result", "accept");
  assert.ok(answers.length >= 5);
  for (const { file, body } of answers) {
    // The request must name exactly the drafts the answer accounts for.
    const sent = goodRequest();
    if (!body.outcome) {
      const ids = [...body.imported, ...body.skipped].map((item: any) => item.homeJobId);
      sent.jobs = ids.map((id: string) => sent.jobs.find((job: any) => job.homeJobId === id) ?? { homeJobId: id, title: id, unsupportedReason: "x" });
    }
    const f = fixture(body);
    const response = await f.handle(request(sent), path);
    assert.equal(response.status, body.outcome === "error" ? 503 : 200, file);
    assert.deepEqual(await response.json(), body, file);
  }
});

test("every rejected import request fixture is refused before any RPC", async () => {
  const rejected = importFixtures("agent-routine.command", "reject");
  assert.ok(rejected.length >= 6);
  for (const { file, body } of rejected) {
    const f = fixture(goodResult());
    assert.equal((await f.handle(request(body), path)).status, 400, file);
    assert.deepEqual(f.calls, [], file);
  }
});

test("every rejected import answer fixture is a 503 and never forwarded", async () => {
  for (const { file, body } of importFixtures("agent-routine.command-result", "reject")) {
    const f = fixture(body);
    const response = await f.handle(request(goodRequest()), path);
    assert.equal(response.status, 503, file);
    assert.deepEqual(await response.json(), { error: "matrix_503", details: { reason: "store_unavailable" } }, file);
  }
});

test("an import answer that drops a draft, invents one, repeats one, or names two routines alike is a 503", async () => {
  const result = goodResult();
  const bad: Array<[string, unknown]> = [
    ["a draft is missing from the answer", { ...result, imported: result.imported.slice(1) }],
    ["a draft the request never sent", { ...result, imported: [...result.imported, { homeJobId: "invented", routineId: owner }] }],
    ["one draft both imported and skipped", { ...result, skipped: [...result.skipped, { homeJobId: result.imported[0].homeJobId, reason: "quota", note: "x" }] }],
    ["two jobs share one routine", { ...result, imported: result.imported.map((item: any) => ({ ...item, routineId: result.imported[0].routineId })) }],
    ["owner leaked", { ...result, owner }],
    ["bad receipt id", { ...result, receiptId: "nope" }],
    ["skip without a note", { ...result, skipped: [{ homeJobId: result.skipped[0].homeJobId, reason: "unsupported" }] }],
    ["another operation's answer", read("fixtures/agent-command-create-daily.response.json")],
    ["a refusal that import cannot return", { profile: "atum.agent-routine-command-result/1", operation: "import", outcome: "refused", reason: "quota" }],
  ];
  for (const [label, answer] of bad) {
    const f = fixture(answer);
    assert.equal((await f.handle(request(goodRequest()), path)).status, 503, label);
  }
});

test("the import request is closed beyond the fixtures: duplicate ids, bounds, mixed forms, lone surrogates", async () => {
  const good = goodRequest();
  const morning = good.jobs[0];
  const unsupported = good.jobs[2];
  const bad: Array<[string, unknown]> = [
    ["duplicate home job id", { ...good, jobs: [morning, { ...morning }] }],
    ["generation negative", { ...good, generation: -1 }],
    ["generation fractional", { ...good, generation: 1.5 }],
    ["request id uppercase", { ...good, requestId: String(good.requestId).toUpperCase().replace("22800000", "2280000A") }],
    ["title blank", { ...good, jobs: [{ ...morning, title: "  " }] }],
    ["instruction too long", { ...good, jobs: [{ ...morning, instruction: "x".repeat(20_001) }] }],
    ["lone surrogate", { ...good, jobs: [{ ...morning, instruction: "bad \ud800" }] }],
    ["reason blank", { ...good, jobs: [{ ...unsupported, unsupportedReason: " " }] }],
    ["reason too long", { ...good, jobs: [{ ...unsupported, unsupportedReason: "x".repeat(401) }] }],
    ["interval is a valid kind but a draft is not told its activation here", { ...good, jobs: [{ ...morning, schedule: { kind: "cron", expression: "0 8 * * *" } }] }],
    ["enableOnClear missing", { ...good, jobs: [(({ enableOnClear: _e, ...rest }) => rest)(morning)] }],
    ["unsupported with a schedule", { ...good, jobs: [{ ...unsupported, schedule: morning.schedule }] }],
    ["jobs not an array", { ...good, jobs: morning }],
  ];
  for (const [label, body] of bad) {
    const f = fixture(goodResult());
    assert.equal((await f.handle(request(body), path)).status, 400, label);
    assert.deepEqual(f.calls, [], label);
  }
  const exactly16 = { ...good, jobs: Array.from({ length: 16 }, (_, index) => ({ ...morning, homeJobId: `j${index}` })) };
  const ok = fixture({ ...goodResult(), imported: exactly16.jobs.map((job: any, index: number) => ({ homeJobId: job.homeJobId,
    routineId: `22800000-0000-4000-8000-00000000${String(100 + index).padStart(4, "0")}` })), skipped: [] });
  assert.equal((await ok.handle(request(exactly16), path)).status, 200, "16 jobs is the bound");
});
