import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { startNativeAppBotsPostgres } from "./app-bots-native-postgres.mjs";

const platform = process.cwd();
const pgBin = process.env.POSTGRES17_BIN ?? "/opt/homebrew/opt/postgresql@17/bin";
const database = await startNativeAppBotsPostgres({ platform, pgBin, maximum: "0260" });

function psql(args) {
  return execFileSync(`${pgBin}/psql`, [
    "-X", "-At", "-v", "ON_ERROR_STOP=1",
    "-h", database.database.host,
    "-p", String(database.port),
    "-U", database.database.user,
    "-d", database.database.database,
    ...args,
  ], { encoding: "utf8" });
}

try {
  const legacyTap = psql(["-f", "supabase/tests/0053_app_account_claims.test.sql"]);
  assert.equal((legacyTap.match(/^ok \d+ - /gmu) ?? []).length, 76, "0053 legacy assertion count changed");
  assert.doesNotMatch(legacyTap, /^not ok /mu);
  assert.match(legacyTap, /^1\.\.76$/mu);

  const tap = psql(["-f", "supabase/tests/0258_app_onboarding_provider.test.sql"]);
  assert.equal((tap.match(/^ok \d+ - /gmu) ?? []).length, 35, "0258 assertion count changed");
  assert.doesNotMatch(tap, /^not ok /mu);
  assert.match(tap, /^1\.\.35$/mu);

  const firstValueTap = psql(["-f", "supabase/tests/0260_app_onboarding_first_value.test.sql"]);
  assert.equal((firstValueTap.match(/^ok \d+ - /gmu) ?? []).length, 30, "0260 assertion count changed");
  assert.doesNotMatch(firstValueTap, /^not ok /mu);
  assert.match(firstValueTap, /^1\.\.30$/mu);

  psql(["-f", "supabase/rollbacks/0260_app_onboarding_first_value.down.sql"]);
  const rollback = psql(["-c", `select json_build_object(
    'table_removed',to_regclass('atum_private.app_onboarding_first_value_deliveries') is null,
    'claim_removed',to_regprocedure('atum.claim_app_onboarding_first_value_delivery(integer,text)') is null,
    'guarded_kept',to_regprocedure('atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text)') is not null)`]).trim();
  assert.deepEqual(JSON.parse(rollback), { table_removed: true, claim_removed: true, guarded_kept: true });

  psql(["-f", "supabase/migrations/0260_app_onboarding_first_value.sql"]);
  const reappliedTap = psql(["-f", "supabase/tests/0260_app_onboarding_first_value.test.sql"]);
  assert.equal((reappliedTap.match(/^ok \d+ - /gmu) ?? []).length, 30, "0260 reapply assertion count changed");
  assert.doesNotMatch(reappliedTap, /^not ok /mu);
  assert.match(reappliedTap, /^1\.\.30$/mu);

  process.stdout.write(`APP_ONBOARDING_PROVIDER_OK migrations=${database.migrations} legacy_assertions=76 assertions=65 rollback=true reapply_assertions=30\n`);
} finally {
  await database.close();
}
