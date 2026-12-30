import { createHash } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repositoryRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");

export const STAGING_UPGRADE_BASELINE = "0031";
export const STAGING_UPGRADE_HEAD = "0045";
export const STAGING_UPGRADE_BATCHES = Object.freeze([
  Object.freeze({ id: "B1", versions: Object.freeze(["0032", "0033", "0034"]) }),
  Object.freeze({ id: "B2", versions: Object.freeze(["0035", "0036", "0037"]) }),
  Object.freeze({ id: "B3", versions: Object.freeze(["0038"]) }),
  Object.freeze({ id: "B4", versions: Object.freeze(["0039", "0040", "0041"]) }),
  Object.freeze({ id: "B5", versions: Object.freeze(["0042", "0043"]) }),
  Object.freeze({ id: "B6", versions: Object.freeze(["0044", "0045"]) }),
]);

const paths = Object.freeze({
  package: "package.json",
  workflow: ".github/workflows/ci.yml",
  preflight: "scripts/sql/staging-upgrade-preflight.sql",
  postflight: "scripts/sql/staging-upgrade-postflight.sql",
  affectedSchema: "scripts/sql/staging-upgrade-affected-schema.sql",
  affected0031Clean: "scripts/fixtures/staging-upgrade-affected-schema-0031-clean.txt",
  affected0031Drift: "scripts/fixtures/staging-upgrade-affected-schema-0031-accepted-drift.txt",
  affected0045Clean: "scripts/fixtures/staging-upgrade-affected-schema-0045-clean.txt",
  previousAuthority: "docs/operations/2026-08-11-atum-dev-isolated-upgrade-authority-v2.md",
  authority: "docs/operations/2026-08-11-atum-dev-isolated-upgrade-authority-v3.md",
  runbook: "docs/operations/atum-dev-isolated-0031-0045-upgrade.md",
});

const expectedAffectedFixtureSha256 = Object.freeze({
  [paths.affected0031Clean]: "21316c8656c059f7f8b1ef40b30a374e1d5f61e9a1e58536b26e4da0fe4826f7",
  [paths.affected0031Drift]: "9e325b0e2323239403903476db7a294e84f2bfd4042d49c8f6cf9fc5087a4a3b",
  [paths.affected0045Clean]: "95e8c71136c66e6a66658187c5b73f3595052f1fa3b523dd9cbe1ca198553930",
});

const expectedClientVersionCanonicalization = `      when constraint_entry.conname = 'device_installations_client_version_check'
       and pg_get_constraintdef(constraint_entry.oid, false) in (
         'CHECK ((((char_length(client_version) >= 1) AND (char_length(client_version) <= 100)) AND (client_version !~ ''[[:space:]]''::text)))',
         'CHECK (((char_length(client_version) >= 1) AND (char_length(client_version) <= 100) AND (client_version !~ ''[[:space:]]''::text)))'
       )
      then 'CHECK (((char_length(client_version) >= 1) AND (char_length(client_version) <= 100) AND (client_version !~ ''[[:space:]]''::text)))'
      else pg_get_constraintdef(constraint_entry.oid, false)`;

const expectedDirectTransportFence = `case "$ATUM_I1_STAGING_DB_URL" in
  *fixtureprojectref001*) exit 64 ;;
  *pooler*|*supavisor*|*pgbouncer*|*aws-0-*|*aws-1-*|*:6543*) exit 64 ;;
  *@db.fixtureprojectref002.supabase.co:5432/*) ;;
  *) exit 64 ;;
esac`;

const expectedBaselineVersions = Object.freeze([
  "0001", "0002", "0003", "0004", "0005", "0006", "0007", "0008",
  "0012", "0013", "0014", "0015", "0016", "0017", "0018", "0019",
  "0020", "0021", "0022", "0023", "0024", "0025", "0026", "0027",
  "0028", "0029", "0030", "0031",
]);

const expectedBatchMaxima = Object.freeze(STAGING_UPGRADE_BATCHES.map((batch) => batch.versions.at(-1)));
const expectedUpgradeVersions = Object.freeze(STAGING_UPGRADE_BATCHES.flatMap((batch) => batch.versions));

function invalid(code) {
  throw new Error(`STAGING_UPGRADE_PLAN_INVALID ${code}`);
}

function requireCondition(condition, code) {
  if (!condition) invalid(code);
}

function makeReader(root, overrides) {
  return (path) => {
    if (Object.hasOwn(overrides, path)) return overrides[path];
    try {
      return readFileSync(join(root, path), "utf8");
    } catch {
      invalid(`unavailable:${path}`);
    }
  };
}

function parseMarker(source, name, code) {
  const match = source.match(new RegExp(`^-- ${name}=([^\\r\\n]+)$`, "mu"));
  requireCondition(match, code);
  return match[1].split(",").map((value) => value.trim()).filter(Boolean);
}

function numericMigrations(names) {
  return names
    .filter((name) => /^\d{4}_.+\.sql$/u.test(name))
    .map((name) => ({ name, version: name.slice(0, 4) }))
    .sort((left, right) => left.version.localeCompare(right.version) || left.name.localeCompare(right.name));
}

function exactList(actual, expected, code) {
  requireCondition(JSON.stringify(actual) === JSON.stringify(expected), code);
}

function assertReadOnlySql(source, kind) {
  requireCondition(/^\\set ON_ERROR_STOP on$/mu.test(source), `${kind}_on_error_stop`);
  requireCondition(/\bbegin;[\s\S]{0,160}\bset transaction read only;/iu.test(source), `${kind}_read_only_transaction`);
  requireCondition(/\bset local statement_timeout\s*=\s*'30s';/iu.test(source), `${kind}_statement_timeout`);
  requireCondition(/\b(?:commit|rollback);\s*$/iu.test(source), `${kind}_transaction_end`);
  requireCondition(!/^\s*(?:insert|update|delete|truncate|alter|drop|create|grant|revoke|do)\b/imu.test(source), `${kind}_mutation`);
  requireCondition(!/^\s*\\(?:!|copy)\b/imu.test(source), `${kind}_psql_escape`);
  requireCondition(!/\b(?:credential_digest|api_key|service_role_key)\b/iu.test(source), `${kind}_sensitive_field`);

  const outputSection = source.split("-- STAGING_UPGRADE_OUTPUT").at(-1) ?? "";
  requireCondition(!/\bsecret_hash\b/iu.test(outputSection), `${kind}_secret_hash_output`);
}

export function inspectStagingUpgradePlan({ root = repositoryRoot, overrides = {}, migrationNames, batches = STAGING_UPGRADE_BATCHES } = {}) {
  const read = makeReader(root, overrides);
  const packageJson = JSON.parse(read(paths.package));
  const workflow = read(paths.workflow);
  const preflight = read(paths.preflight);
  const postflight = read(paths.postflight);
  const affectedSchema = read(paths.affectedSchema);
  const previousAuthority = read(paths.previousAuthority);
  const authority = read(paths.authority);
  const normalizedAuthority = authority.replace(/\s+/gu, " ");
  const runbook = read(paths.runbook);
  const normalizedRunbook = runbook.replace(/\s+/gu, " ");
  const s0Section = runbook.match(/^## S0\b([\s\S]*?)^## S1\b/mu)?.[1] ?? "";
  const normalizedS0 = s0Section.replace(/\s+/gu, " ");
  const migrations = numericMigrations(migrationNames ?? readdirSync(join(root, "supabase/migrations")));

  const duplicateVersions = migrations
    .map(({ version }) => version)
    .filter((version, index, versions) => versions.indexOf(version) !== index);
  requireCondition(duplicateVersions.length === 0, "duplicate_migration_version");
  const historicalMigrations = migrations.filter(({ version }) => version <= STAGING_UPGRADE_HEAD);
  requireCondition(historicalMigrations.at(-1)?.version === STAGING_UPGRADE_HEAD, "migration_head");

  const diskBaseline = historicalMigrations
    .filter(({ version }) => version <= STAGING_UPGRADE_BASELINE)
    .map(({ version }) => version);
  const diskUpgrade = historicalMigrations
    .filter(({ version }) => version > STAGING_UPGRADE_BASELINE)
    .map(({ version }) => version);
  exactList(diskBaseline, expectedBaselineVersions, "baseline_lineage");
  exactList(diskUpgrade, expectedUpgradeVersions, "upgrade_lineage");

  const candidateBatchVersions = batches.flatMap((batch) => batch.versions);
  requireCondition(batches[2]?.versions.length === 1 && batches[2].versions[0] === "0038", "0038_isolation");
  exactList(candidateBatchVersions, expectedUpgradeVersions, "batch_coverage");
  exactList(batches.map((batch) => batch.versions.at(-1)), expectedBatchMaxima, "batch_maxima");
  requireCondition(batches.length === 6, "batch_count");

  assertReadOnlySql(preflight, "preflight");
  assertReadOnlySql(postflight, "postflight");
  assertReadOnlySql(affectedSchema, "affected_schema");
  exactList(parseMarker(preflight, "STAGING_UPGRADE_BASELINE_VERSIONS", "preflight_baseline_marker"), expectedBaselineVersions, "preflight_baseline_versions");
  exactList(parseMarker(postflight, "STAGING_UPGRADE_BATCH_MAXIMA", "postflight_batch_marker"), expectedBatchMaxima, "postflight_batch_maxima");
  exactList(
    parseMarker(affectedSchema, "STAGING_UPGRADE_AFFECTED_FUNCTIONS", "affected_schema_function_marker"),
    ["claim_device_execution", "claim_device_execution_transport_internal", "record_device_heartbeat", "resolve_device_installation"],
    "affected_schema_functions",
  );
  requireCondition(
    affectedSchema.includes("not attribute.attisdropped")
      && affectedSchema.includes("pg_get_constraintdef(constraint_entry.oid, false)")
      && affectedSchema.includes("md5(pg_get_functiondef(procedure_entry.oid))")
      && affectedSchema.includes("set local search_path = pg_catalog, public;")
      && affectedSchema.indexOf("set local search_path = pg_catalog, public;")
        < affectedSchema.indexOf("-- STAGING_UPGRADE_OUTPUT")
      && affectedSchema.includes(expectedClientVersionCanonicalization)
      && !affectedSchema.includes("ordinal_position"),
    "affected_schema_catalog_shape",
  );
  for (const [fixturePath, expectedSha256] of Object.entries(expectedAffectedFixtureSha256)) {
    const fixture = read(fixturePath);
    requireCondition(
      createHash("sha256").update(fixture).digest("hex") === expectedSha256,
      `affected_schema_fixture:${fixturePath}`,
    );
  }
  for (const field of [
    "capabilities_column_count",
    "capabilities_is_nullable",
    "capabilities_column_default",
    "capabilities_validated_bound_count",
  ]) {
    requireCondition(preflight.includes(`as ${field}`), `preflight_${field}`);
    requireCondition(postflight.includes(`as ${field}`), `postflight_${field}`);
  }
  requireCondition(
    preflight.includes("pg_get_constraintdef(oid) = 'CHECK ((cardinality(capabilities) <= 256))'")
      && postflight.includes("pg_get_constraintdef(oid) = 'CHECK ((cardinality(capabilities) <= 256))'"),
    "capabilities_bound_definition",
  );
  requireCondition(!/^\s*\\quit\b/imu.test(postflight), "postflight_fail_closed_quit");
  requireCondition((postflight.match(/select 1 \/ 0 as staging_upgrade_postflight_invalid;/gu) ?? []).length === 2, "postflight_fail_closed_guards");

  for (const stop of Array.from({ length: 8 }, (_, index) => `S${index}`)) {
    requireCondition(new RegExp(`^## ${stop}\\b`, "mu").test(runbook), `runbook_stop_${stop}`);
  }
  requireCondition(runbook.includes("atum-dev-isolated") && runbook.includes("fixtureprojectref002"), "runbook_target_identity");
  requireCondition(
    previousAuthority.includes("Status: **SUPERSEDED — stopped before the B1 dry run; no hosted migration or data mutation ran**.")
      && previousAuthority.includes("Successor: [`2026-08-11-atum-dev-isolated-upgrade-authority-v3.md`]"),
    "previous_authority_superseded",
  );
  requireCondition(runbook.includes("fixtureprojectref001") && /fixtureprojectref001[\s\S]{0,240}(?:forbidden|refus|must not|never)/iu.test(runbook), "runbook_production_refusal");
  requireCondition(runbook.includes(expectedDirectTransportFence), "runbook_executable_target_fence");
  requireCondition(
    normalizedRunbook.includes("The exact direct PostgreSQL endpoint is the only permitted transport")
      && normalizedRunbook.includes("db.fixtureprojectref002.supabase.co`, port `5432`")
      && normalizedRunbook.includes("Pooler and session-pooler transports are forbidden")
      && normalizedRunbook.includes("## S5b — direct transport authority")
      && runbook.indexOf("## S5 — hosted read-only preflight") < runbook.indexOf("## S5b — direct transport authority")
      && runbook.indexOf("## S5b — direct transport authority") < runbook.indexOf("## S6 — owner-approved application and per-batch postflight")
      && normalizedRunbook.includes("psql -qXAt \"$ATUM_I1_STAGING_APPLY_URL\" -v ON_ERROR_STOP=1 <<'SQL'")
      && normalizedRunbook.includes("show lock_timeout; show statement_timeout; show idle_in_transaction_session_timeout;")
      && normalizedRunbook.includes("select current_setting('lock_timeout'), pg_backend_pid();")
      && (runbook.match(/select current_setting\('lock_timeout'\), pg_backend_pid\(\);/gu) ?? []).length === 2
      && normalizedRunbook.includes("session-continuity sanity check, not proof that the transport is unpooled")
      && !/dedicated-backend proof/iu.test(runbook)
      && normalizedRunbook.includes("repeat this complete command immediately before B1 regardless of elapsed time")
      && normalizedRunbook.includes("Do not lower the required settings, mutate role/database defaults, or retry through a pooler")
      && !/@(?:[^\s/]*\.)?(?:pooler|supavisor|pgbouncer)[^\s/]*:\d+\//iu.test(runbook),
    "runbook_transport_authority",
  );
  requireCondition(runbook.includes("Supabase-shaped PostgreSQL 17"), "runbook_supabase_restore_target");
  requireCondition(runbook.includes("lock_timeout%3D3s") && runbook.includes("statement_timeout%3D60s") && runbook.includes("statement_timeout%3D300s"), "runbook_timeout_uri");
  requireCondition(runbook.includes("canonical_version_count=28") && runbook.includes("noncanonical_history_count=preserved_moon_history_count"), "runbook_baseline_completeness");
  requireCondition(
    normalizedRunbook.includes("1|NO|ARRAY[]::text[]|1")
      && normalizedRunbook.includes("Any additional failure, missing expected assertion, SQL/runtime error, bailout, or changed description is a STOP")
      && normalizedRunbook.includes("The latter must report 24 files / 1157 assertions and `POPULATED_UPGRADE_OK`"),
    "runbook_populated_acceptance_split",
  );
  requireCondition(
    normalizedRunbook.includes("scripts/sql/staging-upgrade-affected-schema.sql")
      && normalizedRunbook.includes("scripts/fixtures/staging-upgrade-affected-schema-0031-accepted-drift.txt")
      && normalizedRunbook.includes("scripts/fixtures/staging-upgrade-affected-schema-0031-clean.txt")
      && normalizedRunbook.includes("scripts/fixtures/staging-upgrade-affected-schema-0045-clean.txt")
      && normalizedRunbook.includes("Any other byte difference is a STOP")
      && normalizedRunbook.includes("they must be `0`, empty, empty, `0` at S5 and through B1's predecessor")
      && normalizedRunbook.includes("exactly `1`, `NO`, `ARRAY[]::text[]`, `1` at every postflight from B1 onward"),
    "runbook_affected_schema_execution",
  );
  requireCondition(runbook.includes("applied=NOT_STARTED"), "runbook_honesty_fence");
  requireCondition(!/kill[\s-]+operator/iu.test(runbook), "runbook_no_kill_operator");
  requireCondition(
    normalizedS0.includes("- the sole owner-operator, who holds both roles;")
      && !/(?:non-\s*author|abort\s+witness|stop\s+authority|kill\s+authority|separate\s+(?:human|operator|person|reviewer|witness)|second\s+(?:human|person|operator|reviewer))/iu.test(normalizedS0),
    "runbook_sole_operator",
  );
  requireCondition(
    normalizedS0.includes("- the intended B3 statement-timeout profile, either 60 seconds or 300 seconds;")
      && /- the pre-committed decision rule for a partial apply:[\s\S]{0,240}restored rollback[\s\S]{0,120}reviewed forward fix/iu.test(normalizedS0)
      && normalizedS0.includes("no decision may be authored inside the window"),
    "runbook_precommitted_partial_apply_rule",
  );
  requireCondition(
    normalizedS0.includes("- any mandatory isolated-staging database-password rotation,")
      && normalizedS0.includes("Management API token handling through `curl --config -`")
      && normalizedS0.includes("new-success/old-failure verification before Keychain replacement")
      && normalizedAuthority.includes("PATCH /v1/projects/fixtureprojectref002/database/password")
      && normalizedAuthority.includes("curl --config -")
      && normalizedAuthority.includes("Inline `-H`, `-d`, or `--data` secrets are forbidden")
      && normalizedAuthority.includes("64 lowercase hexadecimal characters")
      && normalizedAuthority.includes("Only after both checks pass, overwrite the existing macOS Keychain item through stdin")
      && normalizedAuthority.includes("Forbidden target: production ref `fixtureprojectref001`")
      && normalizedAuthority.includes("Required transport: exact direct endpoint `db.fixtureprojectref002.supabase.co:5432`")
      && normalizedAuthority.includes("Forbidden transports: any pooler, Supavisor, PgBouncer, `aws-0-*`, `aws-1-*`, or port `6543` host")
      && normalizedAuthority.includes("no hosted migration or data mutation occurred after the accepted dump")
      && normalizedAuthority.includes("two `pg_backend_pid()` probes inside one explicit transaction return the same value")
      && normalizedAuthority.includes("must be repeated in full immediately before the B1 dry run")
      && !/second (?:human|person|operator|reviewer)/iu.test(authority),
    "runbook_rotation_authority",
  );
  requireCondition(
    normalizedS0.includes("UTC start and end")
      && normalizedS0.includes("Authority expires the moment")
      && /After any hard STOP the window is over:[\s\S]{0,160}run no further hosted command/iu.test(normalizedS0),
    "runbook_authority_expiry",
  );
  requireCondition(
    (runbook.match(/-v ON_ERROR_STOP=1/gu) ?? []).length === 4
      && normalizedRunbook.includes("The second command is forbidden unless the first lists exactly the current batch and the current UTC time is inside the recorded S0 window.")
      && normalizedRunbook.includes("If any migration already committed, stop the whole window; do not continue to the next batch and do not run ad-hoc reversal SQL."),
    "runbook_stop_semantics",
  );
  requireCondition(!/CI green|hosted upgrade (?:is )?(?:proved|rehearsed)|rollback tested/iu.test(runbook), "runbook_false_claim");
  for (const batch of STAGING_UPGRADE_BATCHES) {
    const exactSequence = batch.versions.join(", ");
    requireCondition(runbook.includes(`| ${batch.id} | ${exactSequence} |`), `runbook_batch_${batch.id}`);
  }

  requireCondition(packageJson.scripts?.["verify:staging-upgrade-plan"] === "node scripts/verify-staging-upgrade-plan.mjs", "verify_script_registration");
  requireCondition(packageJson.scripts?.["test:staging-upgrade-plan"] === "node --test scripts/verify-staging-upgrade-plan.test.mjs", "test_script_registration");
  requireCondition(workflow.includes("pnpm verify:staging-upgrade-plan && pnpm test:staging-upgrade-plan"), "workflow_registration");

  return Object.freeze({
    baseline: STAGING_UPGRADE_BASELINE,
    head: STAGING_UPGRADE_HEAD,
    batchCount: STAGING_UPGRADE_BATCHES.length,
    applied: "NOT_STARTED",
  });
}

export function renderStagingUpgradePlan(report) {
  return `STAGING_UPGRADE_PLAN_OK baseline=${report.baseline} head=${report.head} batches=${report.batchCount} applied=${report.applied}`;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  console.log(renderStagingUpgradePlan(inspectStagingUpgradePlan()));
}
