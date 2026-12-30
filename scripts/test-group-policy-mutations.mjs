// Each mutation is applied only to the disposable G1 project, and restored in
// finally. These are negative proofs of concrete unauthorized-access fences.
import { execFileSync, spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import assert from "node:assert/strict";
const root = resolve(import.meta.dirname, "..");
const args = ["exec", "-i", "supabase_db_atum-group-foundation", "psql", "-XAt", "-v", "ON_ERROR_STOP=1", "-U", "postgres", "-d", "postgres"];
function sql(input) { return execFileSync("docker", args, { input, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] }).trim(); }
const suite = readFileSync(resolve(root, "supabase/tests/0086_group_conversation_foundation.test.sql"), "utf8");
assert.equal(sql("select creation_enabled from atum_private.group_runtime_settings"), "f", "mutation suite requires the original disabled gate");
function prove(name, apply, restore, expectedAssertion) {
  try {
    sql(apply);
    const result = spawnSync("docker", args, { input: suite, encoding: "utf8" });
    const failures = (result.stdout ?? "").split("\n").filter((line) => line.startsWith("not ok "));
    assert.ok(failures.some((line) => line.includes(expectedAssertion)), `${name}:mutation was not caught by ${expectedAssertion}`);
    console.log(`GROUP_MUTATION_CAUGHT ${name}`);
  } finally { sql(restore); }
}
const readDefinition = sql("select pg_get_functiondef('atum.can_read_raw_message(uuid,timestamptz)'::regprocedure)");
assert.ok(readDefinition.includes("and participant.left_at is null"));
prove("departed-history", readDefinition.replace("and participant.left_at is null", ""), readDefinition,
  "raw message predicate denies departed user");
const policyPrefix = 'drop policy "users select own normal conversations" on atum.conversations; create policy "users select own normal conversations" on atum.conversations for select using ';
prove("creator-bypass", policyPrefix + "(mode='normal' and ((select auth.uid())=user_id or atum.is_conversation_participant(id)));",
  policyPrefix + "(mode='normal' and ((kind<>'group' and (select auth.uid())=user_id) or atum.is_conversation_participant(id)));",
  "former creator has no group ownership bypass");
const enqueue = sql("select pg_get_functiondef('atum.enqueue_mention_message_for(uuid,uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)'::regprocedure)");
assert.ok(enqueue.includes("if atum.is_group_conversation(target_conversation_id) then"));
prove("legacy-enqueue", enqueue.replace("if atum.is_group_conversation(target_conversation_id) then", "if false then"), enqueue,
  "legacy mention enqueue never accepts a room");
prove("departure-cancellation", "alter table atum.conversation_participants disable trigger group_departure_revoke_jobs;",
  "alter table atum.conversation_participants enable trigger group_departure_revoke_jobs;",
  "departure terminally cancels already-claimed work");
// 0087 creates these routines with PUBLIC EXECUTE when 0074 is held out.
// Prove the authority suite catches that state, then apply the real repair.
const historySuite = readFileSync(resolve(root, "supabase/tests/0093_group_history_rpc_privileges.test.sql"), "utf8");
const historyRepair = readFileSync(resolve(root, "supabase/migrations/0093_group_history_rpc_privileges.sql"), "utf8");
try {
  sql("grant execute on function atum.desktop_p2p_history_sync_v1(uuid,uuid,uuid,integer) to public;");
  const result = sql(historySuite);
  assert.ok(result.split("\n").some(line => line.startsWith("not ok ") && line.includes("anon cannot choose server authority")), "history PUBLIC EXECUTE mutation was not caught");
  console.log("GROUP_MUTATION_CAUGHT history-public-execute");
} finally {
  sql(historyRepair);
}
assert.ok(!sql(historySuite).split("\n").some(line => line.startsWith("not ok ")), "history ACL repair did not restore the authority contract");
console.log("GROUP_MUTATIONS_COMPLETE count=5");
