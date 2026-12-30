import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import test from "node:test";

const directory = new URL("../supabase/migrations/", import.meta.url);
const migration = "0561_account_deletion_request.sql";
const ledgerCore = "0142_proton_ledger_core.sql";
const readMigration = (file) => readFileSync(new URL(file, directory), "utf8");
const qualifiedName = /\b(?:atum_private|atum|ledger)\.[a-z_][a-z0-9_]*\b/u.source;
const objectDeclaration =
  /^\s*create\s+(?:or\s+replace\s+)?(?:unlogged\s+)?(?:table|function|procedure|(?:materialized\s+)?view|sequence|type|(?:unique\s+)?index)\s+(?:if\s+not\s+exists\s+)?/u.source;
const declarations = new RegExp(objectDeclaration + "(" + qualifiedName + ")", "gim");

test("0561 references only project-owned relations and routines declared by 0561 or earlier", () => {
  const declared = new Set();
  for (const file of readdirSync(directory)) {
    if (!/^\d{4}_.*\.sql$/u.test(file) || file > migration) continue;
    const source = readMigration(file);
    for (const [, name] of source.matchAll(declarations)) declared.add(name.toLowerCase());
    // The vendored ledger creates this unqualified table under its own search path.
    if (file === ledgerCore && /^set local search_path to ledger;\s*$/imu.test(source)
      && /^create table pgledger_accounts\s*\(/imu.test(source)) {
      declared.add("ledger.pgledger_accounts");
    }
  }

  // Keep function bodies and strings used in catalog lookups in scope.
  const sql = readMigration(migration).replaceAll(/--[^\n]*/gu, "");
  const referenced = new Set(sql.toLowerCase().match(new RegExp(qualifiedName, "gu")));
  const missing = [...referenced].filter((name) => !declared.has(name)).sort();
  assert.deepEqual(missing, [], migration + " references objects with no declaration");
});

const replay = "0572_account_deletion_cos_predecessor.sql";
function body(file, name) {
  const source = readMigration(file);
  const signature = source.indexOf(`function ${name}(`);
  assert.ok(signature >= 0, `${file} defines ${name}`);
  const remainder = source.slice(signature);
  const match = /\bas\s+(\$\w*\$)([\s\S]*?)\1;/iu.exec(remainder);
  assert.ok(match, `${file} has a SQL body for ${name}`);
  return match[2];
}

test("0572 retains the 0404 worker authority while requiring approval on held history", () => {
  const predecessor = "0404_company_private_cos_erasure.sql";
  const authorize = "atum_private.company_private_cos_erasure_authorize_one";
  assert.equal(body(replay, authorize), body(predecessor, authorize).replace(
    "p.purge_at>clock_timestamp()", "true /* 0566 held: approval required */"));
  for (const name of ["atum_private.company_private_cos_erasure_controller", "atum.company_private_cos_erasure_worker"]) {
    assert.equal(body(replay, name), body(predecessor, name), name);
  }
});

test("0572 retains 0470's generation tracking and sealed inventory", () => {
  const predecessor = "0470_company_native_erasure.sql";
  for (const name of ["atum_private.company_erasure_reopen", "atum_private.company_erasure_runtime_record",
    "atum_private.company_erasure_unexpected", "atum.company_private_cos_erasure_inventory"]) {
    assert.equal(body(replay, name), body(predecessor, name), name);
  }
});

test("0572 retains 0472's native witness authority", () => {
  const predecessor = "0472_company_host_erasure.sql";
  for (const name of ["atum.company_host_erasure", "atum.company_host_erasure_witnesses"]) {
    assert.equal(body(replay, name), body(predecessor, name), name);
  }
});
