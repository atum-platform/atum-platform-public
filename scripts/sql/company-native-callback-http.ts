// Invoked only by the disposable native-PG harness, using real Shell handlers
// and real migrated RPCs. No network or production credentials are involved.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { companyAIExecutionController } from "../../apps/shell/src/lib/company-ai-execution.ts";
import { companyPrivateCosController } from "../../apps/shell/src/lib/company-private-cos-controller.ts";
const f = JSON.parse(process.env.ATUM_CALLBACK_FIXTURE!);
const scope = process.env.ATUM_CALLBACK_SCOPE!;
const lit = (v: unknown) => "'" + String(v).replaceAll("'", "''") + "'";
function sql(query: string) {
  const r = spawnSync(`${process.env.PG_BIN ?? "/opt/homebrew/opt/postgresql@17/bin"}/psql`,
    ["-X", "-qAt", "-h", "127.0.0.1", "-p", process.env.ATUM_CLOUD_TEST_PORT ?? "55438", "-d", "postgres", "-v", "ON_ERROR_STOP=1"],
    { input: query, encoding: "utf8" });
  if (r.status !== 0) throw new Error(r.stderr);
  return r.stdout.trim().split("\n").at(-1)!;
}
const snapshot = () => sql(`select jsonb_build_object('run',(select to_jsonb(r) from atum_private.company_ai_runs r where task=${lit(f.native.taskId)}),'funding',(select jsonb_agg(to_jsonb(r) order by id) from atum_private.company_funding_reservations r where task=${lit(f.native.taskId)}),'operations',(select count(*) from ledger.operations));`);
let legacy = false;
const rpc = async (name: string, args: Record<string, unknown>) => {
  const params = [f.controller, (scope === "native" ? "3" : "7").repeat(64), f.executor,
    ...(scope === "private" ? [args.p_resource] : []), JSON.stringify(args.p_input)].map(lit);
  try { return JSON.parse(sql(`${legacy ? `begin; delete from atum_private.company_agent_native_tasks where task=${lit(f.native.taskId)};` : ""}select atum.${name}(${params.join(",")});${legacy ? "rollback;" : ""}`)); }
  catch (error) {
    if (String(error).includes("company_agent_home_fenced")) throw { status: 403, _error: "denied" };
    throw error;
  }
};
const handle = scope === "native" ? companyAIExecutionController(rpc, { readCompanyAIEvent: async () => ({}) }, () => true)
  : companyPrivateCosController(rpc, { room: async () => ({}), read: async () => ({}) }, () => true);
const body = scope === "native"
  ? { schemaVersion: 1, operation: "complete", taskId: f.native.taskId, invocationId: f.native.invocationId, outcome: "uncertain", usage: { computeSeconds: 0 } }
  : { schemaVersion: 1, requestId: "75000000-0000-4000-8000-999999999999", taskId: f.native.taskId, outcome: "uncertain", computeSeconds: 0 };
const path = scope === "native" ? [f.executor, "invocations"] : ["executors", f.executor, "receipt"];
async function callback(attempt?: number) {
  return handle(new Request("https://api.test/callback", { method: "POST", headers: {
    "content-type": "application/json", authorization: `Bearer ${"b".repeat(43)}`, "x-atum-controller": f.controller },
    body: JSON.stringify({ ...body, ...(attempt === undefined ? {} : { nativeAttempt: attempt }) }) }), path);
}
const before = snapshot();
for (const attempt of [undefined, Number(process.env.ATUM_CALLBACK_ATTEMPT) - 1]) {
  assert.equal((await callback(attempt)).status, 403);
  assert.equal(snapshot(), before, "refused callback changed run/funding/ledger");
}
legacy = true;
assert.equal((await callback()).status, 200, "never-native callbacks must remain compatible");
assert.equal(snapshot(), before);
legacy = false;
assert.equal((await callback(Number(process.env.ATUM_CALLBACK_ATTEMPT))).status, 200);
assert.notEqual(snapshot(), before, "fresh callback did not settle");
console.log(`COMPANY_CALLBACK_HTTP_OK scope=${scope} assertions=8`);
