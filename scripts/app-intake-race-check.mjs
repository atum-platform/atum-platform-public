import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { Client } from "pg";

const port = Number(process.argv[2]);
assert(Number.isInteger(port) && port > 0 && port <= 65535, "supply the disposable native PostgreSQL port");
const database = { host: "127.0.0.1", port, user: "postgres", database: "postgres", statement_timeout: 5000 };
const intake = new Client(database);
const operator = new Client(database);
const owner = "59800000-0000-4000-8000-000000000001";
const app = "59800000-0000-4000-8000-000000000010";
const version = "59800000-0000-4000-8000-000000000011";
const credential = "59800000-0000-4000-8000-000000000012";
const successor = "59800000-0000-4000-8000-000000000019";
const origin = "https://intake-moon-test.example";
const digest = "a".repeat(64);
const sha256 = value => createHash("sha256").update(value).digest("hex");

try {
  await Promise.all([intake.connect(), operator.connect()]);
  const result = await intake.query("select current_setting('atum.cloud_native_test', true) as disposable");
  assert.equal(result.rows[0].disposable, "true", "run only against the native test harness");
  const fixture = await readFile(new URL("../supabase/tests/fixtures/app-intake-direct.sql", import.meta.url), "utf8");
  await intake.query(fixture);
  await intake.query("select pg_temp.register_link(f, '7') from intake_apps f where app = $1", [app]);
  await intake.query("update atum.app_claim_lifecycle_outbox set delivered_at = clock_timestamp() where app_id = $1", [app]);
  await intake.query("select atum.app_bot_consent($1, 'intake-moon-test', 1, 'vi', 'desktop')", [owner]);
  await intake.query(`insert into atum.app_versions(id, app_id, version, runtime_kind, runtime_base_url,
    protocol_version, manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
    values ($1, $2, '2.0', 'remote', $3, 2, repeat('e',64), repeat('c',64), 'approved', 'passed', repeat('d',64))`,
  [successor, app, origin]);

  const rpc = async (name, args) => {
    const parameters = args.map((_, index) => `$${index + 1}`).join(", ");
    return (await intake.query(`select atum.${name}(${parameters}) as result`, args)).rows[0].result;
  };
  const setup = () => rpc("app_bot_intake_setup", [owner, app, version, digest]);
  const initiated = await setup();
  assert.equal(initiated?.state, "ready");
  const issue = locale => rpc("app_bot_intake_issue", [owner, app, version, digest, origin, initiated.initiation_id, locale]);
  const authority = await issue("vi");
  const provider = attest => rpc("app_bot_intake_provider", [app, credential, version, digest, origin, sha256(authority.token), attest]);
  const attestation = await provider(true);
  const redeem = () => rpc("app_bot_intake_redeem", [owner, app, version, digest, origin, initiated.initiation_id,
    authority.binding.link_epoch, authority.binding.session_id, sha256(attestation.receipt)]);
  assert.equal((await redeem())?.error, "room_pending");
  await intake.query("select atum.app_bot_start($1, 'intake-moon-test', gen_random_uuid(), '!intake:atum.test')", [owner]);

  const repin = () => operator.query("update atum.apps set active_version_id = $1 where id = $2", [successor, app]);
  const disable = () => operator.query("update atum.apps set status = 'disabled' where id = $1", [app]);
  const restore = () => operator.query("update atum.apps set status = 'active', active_version_id = $1 where id = $2", [version, app]);
  for (const [label, mutate, operation] of [["repin", repin, () => provider(true)], ["disable", disable, redeem]]) {
    await operator.query("begin");
    await mutate();
    for (const contender of [setup, () => issue("en"), () => provider(false), () => provider(true), redeem]) {
      await assert.rejects(contender, { code: "55P03" }, `${label} in progress should return retryable contention`);
    }
    await operator.query("commit");
    for (const contender of [setup, () => issue("en"), () => provider(false), () => provider(true), redeem]) {
      assert.equal(await contender(), null, `old registration should refuse after ${label} commits`);
    }
    await restore();

    await intake.query("begin");
    assert.ok(await operation(), `${label} reader-first operation should succeed`);
    await operator.query("begin");
    await operator.query("set local lock_timeout = '250ms'");
    await assert.rejects(mutate, { code: "55P03" }, `${label} should wait for the intake transaction's app-row lock`);
    await operator.query("rollback");
    await intake.query("commit");
    await mutate();
    assert.equal(await operation(), null, `replay may not bypass the committed ${label}`);
    await restore();
  }
  console.log("APP_INTAKE_REGISTRATION_RACE_OK repin_and_disable=writer_first,reader_first");
} finally {
  await Promise.allSettled([intake.end(), operator.end()]);
}
