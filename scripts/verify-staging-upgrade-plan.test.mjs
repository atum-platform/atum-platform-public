import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

import {
  STAGING_UPGRADE_BATCHES,
  inspectStagingUpgradePlan,
  renderStagingUpgradePlan,
} from "./verify-staging-upgrade-plan.mjs";

const source = (path) => readFileSync(new URL(`../${path}`, import.meta.url), "utf8");
const preflightPath = "scripts/sql/staging-upgrade-preflight.sql";
const postflightPath = "scripts/sql/staging-upgrade-postflight.sql";
const affectedSchemaPath = "scripts/sql/staging-upgrade-affected-schema.sql";
const affected0031CleanPath = "scripts/fixtures/staging-upgrade-affected-schema-0031-clean.txt";
const previousAuthorityPath = "docs/operations/2026-08-11-atum-dev-isolated-upgrade-authority-v2.md";
const authorityPath = "docs/operations/2026-08-11-atum-dev-isolated-upgrade-authority-v3.md";
const runbookPath = "docs/operations/atum-dev-isolated-0031-0045-upgrade.md";
const packagePath = "package.json";
const workflowPath = ".github/workflows/ci.yml";

function replaceOccurrence(value, needle, replacement, occurrence) {
  let offset = 0;
  let found = -1;
  for (let index = 0; index <= occurrence; index += 1) {
    found = value.indexOf(needle, offset);
    assert.notEqual(found, -1);
    offset = found + needle.length;
  }
  return `${value.slice(0, found)}${replacement}${value.slice(found + needle.length)}`;
}

test("the historical plan covers exactly 0032 through 0045 and never claims application", () => {
  const report = inspectStagingUpgradePlan();
  assert.equal(
    renderStagingUpgradePlan(report),
    "STAGING_UPGRADE_PLAN_OK baseline=0031 head=0045 batches=6 applied=NOT_STARTED",
  );
});

test("0038 remains isolated from every other migration", () => {
  const weakened = STAGING_UPGRADE_BATCHES.map((batch) => ({ ...batch, versions: [...batch.versions] }));
  weakened[2].versions.push("0039");
  assert.throws(
    () => inspectStagingUpgradePlan({ batches: weakened }),
    /STAGING_UPGRADE_PLAN_INVALID 0038_isolation/u,
  );
});

test("a later repository migration does not rewrite the completed historical plan", () => {
  const migrations = [
    "0001_a.sql", "0002_a.sql", "0003_a.sql", "0004_a.sql", "0005_a.sql", "0006_a.sql", "0007_a.sql", "0008_a.sql",
    ...Array.from({ length: 34 }, (_, index) => `${String(index + 12).padStart(4, "0")}_a.sql`),
    "0046_future.sql",
  ];
  assert.equal(
    renderStagingUpgradePlan(inspectStagingUpgradePlan({ migrationNames: migrations })),
    "STAGING_UPGRADE_PLAN_OK baseline=0031 head=0045 batches=6 applied=NOT_STARTED",
  );
});

test("the completed plan still fails if its own 0045 head disappears", () => {
  const migrations = [
    "0001_a.sql", "0002_a.sql", "0003_a.sql", "0004_a.sql", "0005_a.sql", "0006_a.sql", "0007_a.sql", "0008_a.sql",
    ...Array.from({ length: 33 }, (_, index) => `${String(index + 12).padStart(4, "0")}_a.sql`),
    "0046_future.sql",
  ];
  assert.throws(
    () => inspectStagingUpgradePlan({ migrationNames: migrations }),
    /STAGING_UPGRADE_PLAN_INVALID migration_head/u,
  );
});

test("an omitted migration fails exact batch coverage", () => {
  const weakened = STAGING_UPGRADE_BATCHES.map((batch) => ({ ...batch, versions: [...batch.versions] }));
  weakened[3].versions = weakened[3].versions.filter((version) => version !== "0040");
  assert.throws(
    () => inspectStagingUpgradePlan({ batches: weakened }),
    /STAGING_UPGRADE_PLAN_INVALID batch_coverage/u,
  );
});

test("preflight must remain transactionally read-only", () => {
  const weakened = source(preflightPath).replace("set transaction read only;", "set transaction read write;");
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [preflightPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID preflight_read_only_transaction/u,
  );
});

test("preflight rejects a mutation even when it targets another schema", () => {
  const weakened = source(preflightPath).replace(
    "set local statement_timeout = '30s';",
    "set local statement_timeout = '30s';\ndelete from public.profiles;",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [preflightPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID preflight_mutation/u,
  );
});

test("postflight must remain transactionally read-only", () => {
  const weakened = source(postflightPath).replace("set transaction read only;", "set transaction read write;");
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [postflightPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID postflight_read_only_transaction/u,
  );
});

test("the affected-object comparison must remain catalog-based and ordinal-free", () => {
  const weakened = source(affectedSchemaPath).replace(
    "md5(pg_get_functiondef(procedure_entry.oid))",
    "procedure_entry.proname",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [affectedSchemaPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID affected_schema_catalog_shape/u,
  );
});

test("the affected-object comparison fixes role search path before deparsing", () => {
  const weakened = source(affectedSchemaPath).replace(
    "set local search_path = pg_catalog, public;",
    "set local search_path = auth, public;",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [affectedSchemaPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID affected_schema_catalog_shape/u,
  );
});

test("the logical-restore canonicalization remains constrained to the named check", () => {
  const weakened = source(affectedSchemaPath).replace(
    "constraint_entry.conname = 'device_installations_client_version_check'",
    "constraint_entry.contype = 'c'",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [affectedSchemaPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID affected_schema_catalog_shape/u,
  );
});

test("the logical-restore canonicalization cannot drop the exact definition whitelist", () => {
  const weakened = source(affectedSchemaPath).replace(
    "       and pg_get_constraintdef(constraint_entry.oid, false) in (",
    "       and true or pg_get_constraintdef(constraint_entry.oid, false) in (",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [affectedSchemaPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID affected_schema_catalog_shape/u,
  );
});

test("the fixed search path must execute before the catalog snapshot", () => {
  const original = source(affectedSchemaPath);
  const line = "set local search_path = pg_catalog, public;";
  const weakened = original.replace(`${line}\n`, "").replace("-- STAGING_UPGRADE_OUTPUT", `-- STAGING_UPGRADE_OUTPUT\n${line}`);
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [affectedSchemaPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID affected_schema_catalog_shape/u,
  );
});

test("the clean affected-object fixtures are byte pinned", () => {
  const weakened = source(affected0031CleanPath).replace(
    "8bb9c10066aba4b066ed225774732581",
    "00000000000000000000000000000000",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [affected0031CleanPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID affected_schema_fixture:/u,
  );
});

test("a missing batch variable cannot regain the successful psql quit path", () => {
  const guard = "select 1 / 0 as staging_upgrade_postflight_invalid;";
  const weakened = replaceOccurrence(source(postflightPath), guard, "\\quit 3", 0);
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [postflightPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID postflight_fail_closed_quit/u,
  );
});

test("an unknown batch variable cannot regain the successful psql quit path", () => {
  const guard = "select 1 / 0 as staging_upgrade_postflight_invalid;";
  const weakened = replaceOccurrence(source(postflightPath), guard, "\\quit 3", 1);
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [postflightPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID postflight_fail_closed_quit/u,
  );
});

test("the preflight baseline marker is pinned", () => {
  const weakened = source(preflightPath).replace(
    "STAGING_UPGRADE_BASELINE_VERSIONS=0001,",
    "STAGING_UPGRADE_BASELINE_VERSIONS=0002,",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [preflightPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID preflight_baseline_versions/u,
  );
});

test("the postflight batch marker is pinned", () => {
  const weakened = source(postflightPath).replace(
    "STAGING_UPGRADE_BATCH_MAXIMA=0034,0037,0038,0041,0043,0045",
    "STAGING_UPGRADE_BATCH_MAXIMA=0034,0037,0041,0043,0045",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [postflightPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID postflight_batch_maxima/u,
  );
});

test("preflight and postflight must expose the exact capabilities shape", () => {
  for (const path of [preflightPath, postflightPath]) {
    const weakened = source(path).replace("as capabilities_validated_bound_count", "as capabilities_bound");
    assert.throws(
      () => inspectStagingUpgradePlan({ overrides: { [path]: weakened } }),
      new RegExp(`STAGING_UPGRADE_PLAN_INVALID ${path === preflightPath ? "preflight" : "postflight"}_capabilities_validated_bound_count`, "u"),
    );
  }
});

test("preflight cannot expose credential hashes in its output", () => {
  const weakened = source(preflightPath).replace(
    "-- STAGING_UPGRADE_OUTPUT",
    "-- STAGING_UPGRADE_OUTPUT\nselect secret_hash from atum.app_service_credentials;",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [preflightPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID preflight_secret_hash_output/u,
  );
});

test("the runbook cannot omit an owner STOP gate", () => {
  const weakened = source(runbookPath).replace("## S4", "## Gate four");
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_stop_S4/u,
  );
});

test("the runbook must explicitly refuse the production ref", () => {
  const weakened = source(runbookPath).replaceAll("fixtureprojectref001", "production-ref-redacted");
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_production_refusal/u,
  );
});

test("the runbook cannot drop the exact direct-host requirement", () => {
  const weakened = source(runbookPath).replace(
    "*@db.fixtureprojectref002.supabase.co:5432/*) ;;",
    "*fixtureprojectref002*) ;;",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_executable_target_fence/u,
  );
});

test("the runbook cannot admit a pooler transport", () => {
  const weakened = source(runbookPath).replace(
    "*pooler*|*supavisor*|*pgbouncer*|*aws-0-*|*aws-1-*|*:6543*) exit 64 ;;",
    "*pooler*) ;;\n  *supavisor*|*pgbouncer*|*aws-0-*|*aws-1-*|*:6543*) exit 64 ;;",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_executable_target_fence/u,
  );
});

test("the runbook cannot drop the S5b transport gate", () => {
  const weakened = source(runbookPath).replace("## S5b — direct transport authority", "## Transport notes");
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_transport_authority/u,
  );
});

test("the S5b transport gate must remain an executable psql command", () => {
  const weakened = source(runbookPath).replace(
    "psql -qXAt \"$ATUM_I1_STAGING_APPLY_URL\" -v ON_ERROR_STOP=1 <<'SQL'",
    "# inspect the settings manually",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_transport_authority/u,
  );
});

test("the runbook cannot drop the stable-backend proof", () => {
  const weakened = source(runbookPath).replaceAll(
    "select current_setting('lock_timeout'), pg_backend_pid();",
    "select current_setting('lock_timeout');",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_transport_authority/u,
  );
});

test("the runbook cannot claim a hosted application", () => {
  const weakened = source(runbookPath).replaceAll("applied=NOT_STARTED", "application pending");
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_honesty_fence/u,
  );
});

test("the runbook cannot hide populated-data pgTAP exceptions", () => {
  const weakened = source(runbookPath).replace(
    "Any additional failure, missing expected assertion, SQL/runtime error, bailout, or changed\n   description is a STOP",
    "Additional failures may be accepted by the operator",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_populated_acceptance_split/u,
  );
});

test("the runbook cannot orphan the affected-object execution gate", () => {
  const weakened = source(runbookPath).replace(
    "scripts/fixtures/staging-upgrade-affected-schema-0031-accepted-drift.txt",
    "operator-selected-baseline.txt",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID runbook_affected_schema_execution/u,
  );
});

test("the dated authority cannot weaken secret-safe password rotation", () => {
  const weakenedCases = [
    source(authorityPath).replace("curl --config -", "curl -H"),
    source(authorityPath).replace("64 lowercase hexadecimal characters", "unbounded base64 characters"),
    source(authorityPath).replace(
      "Only after both checks pass, overwrite the\nexisting macOS Keychain item through stdin",
      "Update Keychain before checking the old value",
    ),
  ];
  for (const weakened of weakenedCases) {
    assert.throws(
      () => inspectStagingUpgradePlan({ overrides: { [authorityPath]: weakened } }),
      /STAGING_UPGRADE_PLAN_INVALID runbook_rotation_authority/u,
    );
  }
});

test("the superseded v2 authority cannot self-declare a live window", () => {
  const weakened = source(previousAuthorityPath).replace(
    "Status: **SUPERSEDED — stopped before the B1 dry run; no hosted migration or data mutation ran**.",
    "Status: **authorized for the bounded window below; application not started**.",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [previousAuthorityPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID previous_authority_superseded/u,
  );
});

test("the v3 authority cannot weaken direct transport, reuse, or immediate S5b rerun", () => {
  const authority = source(authorityPath);
  const weakenedCases = [
    authority.replace("Required transport: exact direct endpoint", "Preferred transport: direct endpoint"),
    authority.replace("Forbidden transports: any pooler", "Discouraged transports: any pooler"),
    authority.replace("no hosted migration or data mutation occurred after the accepted dump", "the operator observed no relevant drift"),
    authority.replace(
      "must be repeated in full immediately before the B1 dry\n  run",
      "may be reused before the B1 dry\n  run",
    ),
  ];
  for (const weakened of weakenedCases) {
    assert.throws(
      () => inspectStagingUpgradePlan({ overrides: { [authorityPath]: weakened } }),
      /STAGING_UPGRADE_PLAN_INVALID runbook_rotation_authority/u,
    );
  }
});

test("the runbook cannot reintroduce an independent kill operator", () => {
  const runbook = source(runbookPath);
  for (const role of ["kill operator", "kill-operator", "kill\n  operator"]) {
    const weakened = runbook.replace(
      "the sole owner-operator, who holds both roles;",
      `the operator and a separate non-author ${role};`,
    );
    assert.throws(
      () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
      /STAGING_UPGRADE_PLAN_INVALID runbook_no_kill_operator/u,
    );
  }
});

test("the runbook cannot drop the sole owner-operator identification", () => {
  const runbook = source(runbookPath);
  const ownerBullet = "- the sole owner-operator, who holds both roles;\n";
  const weakenedCases = [
    runbook.replace(ownerBullet, ""),
    runbook.replace(
      "the sole owner-operator, who holds both roles;",
      "the operator and a separate non-author abort witness who holds the kill authority;",
    ),
    runbook.replace(ownerBullet, `${ownerBullet}- a separate\n  operator who may halt the window;\n`),
    runbook.replace(ownerBullet, `${ownerBullet}- an abort\n  witness who is not the author;\n`),
    runbook.replace(ownerBullet, `${ownerBullet}- a non-\n  author reviewer present in the window;\n`),
    runbook.replace(ownerBullet, `${ownerBullet}- a second\n  human;\n`),
    runbook.replace(ownerBullet, `${ownerBullet}- a second person who confirms each batch;\n`),
  ];
  for (const weakened of weakenedCases) {
    assert.throws(
      () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
      /STAGING_UPGRADE_PLAN_INVALID runbook_sole_operator/u,
    );
  }
});

test("the runbook cannot drop the pre-committed partial-apply rule", () => {
  const runbook = source(runbookPath);
  const weakenedCases = [
    runbook.replace("pre-committed decision rule for a partial apply", "pre-committed decision rule for retry timing"),
    runbook.replace("- the intended B3 statement-timeout profile, either 60 seconds or 300 seconds;\n", ""),
    runbook.replace("no decision may be authored inside the\nwindow", "a decision may be authored inside the\nwindow"),
  ];
  for (const weakened of weakenedCases) {
    assert.throws(
      () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
      /STAGING_UPGRADE_PLAN_INVALID runbook_precommitted_partial_apply_rule/u,
    );
  }
});

test("the runbook cannot drop objective expiry or automatic STOP termination", () => {
  const runbook = source(runbookPath);
  const weakenedCases = [
    runbook.replace("UTC start and end", "maintenance-window"),
    runbook.replace("Authority expires the\nmoment", "Authority may be extended at any\nmoment"),
    runbook.replace("After any hard STOP the window is over:", "After any hard STOP:"),
  ];
  for (const weakened of weakenedCases) {
    assert.throws(
      () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
      /STAGING_UPGRADE_PLAN_INVALID runbook_authority_expiry/u,
    );
  }
});

test("the runbook cannot weaken the automated stop semantics", () => {
  const runbook = source(runbookPath);
  const weakenedCases = [
    runbook.replaceAll("-v ON_ERROR_STOP=1", ""),
    runbook.replace(
      "The second command is forbidden unless the first lists exactly the current batch",
      "The second command may run after an approximate dry run",
    ),
    runbook.replace(
      "and the current\nUTC time is inside the recorded S0 window.",
      "and the operator believes the authority remains live.",
    ),
    runbook.replace(
      "If any migration already committed, stop the whole window;\ndo not continue to the next batch and do not run ad-hoc reversal SQL.",
      "If any migration already committed, use judgment.",
    ),
  ];
  for (const weakened of weakenedCases) {
    assert.throws(
      () => inspectStagingUpgradePlan({ overrides: { [runbookPath]: weakened } }),
      /STAGING_UPGRADE_PLAN_INVALID (?:runbook_transport_authority|runbook_stop_semantics)/u,
    );
  }
});

test("the package verifier registration is pinned", () => {
  const weakened = source(packagePath).replace(
    '"verify:staging-upgrade-plan": "node scripts/verify-staging-upgrade-plan.mjs"',
    '"verify:staging-upgrade-plan": "true"',
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [packagePath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID verify_script_registration/u,
  );
});

test("the package mutation-suite registration is pinned", () => {
  const weakened = source(packagePath).replace(
    '"test:staging-upgrade-plan": "node --test scripts/verify-staging-upgrade-plan.test.mjs"',
    '"test:staging-upgrade-plan": "true"',
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [packagePath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID test_script_registration/u,
  );
});

test("the CI quality registration is pinned", () => {
  const weakened = source(workflowPath).replace(
    "pnpm verify:staging-upgrade-plan && pnpm test:staging-upgrade-plan",
    "pnpm verify:staging-upgrade-plan",
  );
  assert.throws(
    () => inspectStagingUpgradePlan({ overrides: { [workflowPath]: weakened } }),
    /STAGING_UPGRADE_PLAN_INVALID workflow_registration/u,
  );
});

test("the verifier cannot access networks, secrets, subprocesses, or writes", () => {
  const verifier = source("scripts/verify-staging-upgrade-plan.mjs");
  const nodeImports = [...verifier.matchAll(/from ["'](node:[^"']+)["']/gu)].map((match) => match[1]);
  assert.deepEqual(nodeImports, ["node:crypto", "node:fs", "node:path", "node:url"]);
  assert.doesNotMatch(verifier, /\b(?:import\s*\(|require\s*\()/u);
  assert.doesNotMatch(verifier, /\b(?:fetch|exec|spawn|writeFile|appendFile|rm|unlink|rename)\w*\s*\(/u);
  assert.doesNotMatch(verifier, /process(?:\.env|\[["']env["']\])/u);
});
