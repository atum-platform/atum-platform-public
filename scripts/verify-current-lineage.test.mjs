import assert from "node:assert/strict";
import { mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

import {
  FOUNDATION_MIGRATIONS,
  HOSTED_RECONCILIATION_MIGRATIONS,
  HOTFIX_LINEAGE_RANGE,
  KNOWN_LINEAGE_GAPS,
  PINNED_MIGRATIONS,
  REQUIRED_MIGRATIONS,
  RESERVED_LINEAGE_NUMBERS,
  verifyCurrentLineage,
} from "./verify-current-lineage.mjs";

const REPOSITORY_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const MIGRATION_DIR = path.join(REPOSITORY_ROOT, "supabase", "migrations");

function canonicalMigrationFiles() {
  const reconciliationSet = new Set(HOSTED_RECONCILIATION_MIGRATIONS);
  return readdirSync(MIGRATION_DIR)
    .filter((file) => file.endsWith(".sql") && !reconciliationSet.has(file))
    .sort();
}

function liveMigrationMaximum() {
  return canonicalMigrationFiles().at(-1).slice(0, 4);
}

const canonical = Object.freeze({
  "20260813140707_secure_profile_birth_data_health.sql": "select 1;",
  "0001_atum_schema.sql": "select 1;",
  "0002_zalo_parity.sql": "select 1;",
  "0003_identity_invites.sql": "select 1;",
  "0004_specialist_conversations.sql": "select 1;",
  "0005_progress_messages.sql": "select 1;",
  "0006_assistant_name.sql": "select 1;",
  "0007_assistant_naming_governance.sql": "select 1;",
  "0008_chat_hardening.sql": "select 1;",
  "0012_app_integration_security.sql": [
    "create table atum.apps (id uuid);",
    "create table atum.app_service_credentials (id uuid);",
  ].join("\n"),
  "0013_specialist_turn_dispatch.sql": "create table atum.specialist_turn_jobs (id uuid);",
  "0014_memory_consent_handoffs.sql": [
    "create table atum.app_memory_grants (id uuid);",
    "create table atum.memory_accesses (id uuid);",
    "create table atum.specialist_handoff_packets (id uuid);",
  ].join("\n"),
  "0015_action_workspace_resource_refs.sql": "select 1;",
  "0016_app_integration_kernel.sql": "select 1;",
  "0017_expose_atum_data_api.sql": "select 1;",
  "0018_conversation_safety_kernel.sql": "select 1;",
  "0019_anonymous_conversation_runtime.sql": "select 1;",
  "0020_anonymous_realtime_transport.sql": "select 1;",
  "0021_conversation_provider_kernel.sql": "select 1;",
  "0022_nhan_duyen_policy.sql": "select 1;",
  "0023_rate_limit_clock_fix.sql": "select 1;",
  "0024_app_registry_identity_guard.sql": "select 1;",
  "0025_app_trust_runtime.sql": [
    "create table atum.app_versions (id uuid);",
    "create table atum.app_trust_events (id uuid);",
  ].join("\n"),
  "0026_specialist_invocation_ledger.sql": "alter table atum.specialist_turn_jobs add column invocation_app_version_id uuid;",
  "0027_app_pairwise_identity.sql": [
    "create table atum.app_subjects (id uuid);",
    "create table atum.app_installations (id uuid);",
    "create table atum.app_account_links (id uuid);",
    "create table atum.app_identity_bridge_windows (id uuid);",
    "create table atum.app_identity_events (id uuid);",
  ].join("\n"),
  "0028_memory_consent_context_binding.sql": "alter table atum.memory_accesses add column evidence_version integer;",
  "0029_action_execution_control_plane.sql": [
    "create table atum.action_proposals (id uuid);",
    "create table atum.action_executions (id uuid);",
    "create table atum.action_receipts (id uuid);",
  ].join("\n"),
  "0030_device_pairing_and_leases.sql": [
    "create table atum.device_pairings (id uuid);",
    "create table atum.device_installations (id uuid);",
    "create table atum.device_credentials (id uuid);",
  ].join("\n"),
  "0031_repair_device_repairing.sql": "select 1;",
  "0032_device_transport_remediation.sql": "select 1;",
  "0033_execution_request_signing.sql": "select 1;",
  "0034_device_rotation_and_authority_integrity.sql": "select 1;",
  "0035_memory_subject_binding.sql": "select 1;",
});

function fixture(overrides = {}, removed = []) {
  const directory = mkdtempSync(path.join(os.tmpdir(), "atum-lineage-"));
  const files = { ...canonical, ...overrides };
  for (const name of removed) delete files[name];
  for (const [name, sql] of Object.entries(files)) {
    writeFileSync(path.join(directory, name), sql);
  }
  return directory;
}

test("accepts one canonical main lineage", () => {
  const directory = fixture();
  try {
    assert.deepEqual(verifyCurrentLineage(directory), {
      migrationCount: PINNED_MIGRATIONS.length,
      maxNumber: "0035",
      pinnedMaxNumber: "0035",
    });
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("requires the exact hosted reconciliation migration without changing canonical count", () => {
  const [reconciliation] = HOSTED_RECONCILIATION_MIGRATIONS;
  const directory = fixture({}, [reconciliation]);
  try {
    assert.throws(
      () => verifyCurrentLineage(directory),
      /missing hosted reconciliation migration/,
    );
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects an unrecognized timestamped migration", () => {
  const directory = fixture({ "20260815120000_untracked_hosted_change.sql": "select 1;" });
  try {
    assert.throws(
      () => verifyCurrentLineage(directory),
      /invalid migration filename/,
    );
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("accepts a new migration appended above the pinned lineage", () => {
  const directory = fixture({ "0036_future_delta.sql": "select 1;" });
  try {
    assert.deepEqual(verifyCurrentLineage(directory), {
      migrationCount: PINNED_MIGRATIONS.length + 1,
      maxNumber: "0036",
      pinnedMaxNumber: "0035",
    });
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits C1 providers and the line-up revision above the merged chain through 0239", () => {
  const issued = Object.fromEntries(Array.from({ length: 239 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued,
    "0240_cloud_access_status_provider.sql": "select 1;",
    "0241_google_connection_provider.sql": "select 1;",
    "0242_managed_model_lineup_policy.sql": "select 1;",
  });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0242");
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0233"));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits morning brief 0273 while independent brain generation 0272 stays reserved", () => {
  const issued = Object.fromEntries(Array.from({ length: 271 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0273_main_agent_morning_brief.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0273");
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0272"));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("tracks Release B allocations and every 0342-0351 slot through the live migration maximum", () => {
  assert.equal(RESERVED_LINEAGE_NUMBERS.includes("0315"), false);
  for (const number of ["0316", "0317", "0318"]) assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number));
  for (const number of ["0320", "0321", "0322", "0323", "0324", "0325", "0326", "0329", "0331", "0333"])
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number));
  for (const number of ["0345", "0346", "0347"])
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number));
  const files = new Set(readdirSync(MIGRATION_DIR));
  assert.ok(files.has("0320_team_space_project_brain_admission.sql"));
  assert.ok(files.has("0321_company_ai_identity.sql"));
  assert.ok(files.has("0329_company_reader_controller_facts.sql"));
  assert.ok(files.has("0330_canonical_agent_room_bind.sql"));
  assert.ok(files.has("0334_company_verified_event_facts.sql"));
  assert.ok(files.has("0342_agent_source_registry.sql"));
  assert.ok(files.has("0343_company_board_welcome.sql"));
  assert.ok(files.has("0344_team_space_room_mentions.sql"));
  assert.ok(files.has("0348_company_board_live_revision.sql"));
  assert.ok(files.has("0349_bot_api_storage_sweeper.sql"));
  assert.ok(files.has("0350_bot_api_webhook_app_origins.sql"));
  assert.ok(files.has("0351_company_board_v11_platform.sql"));
  for (const number of Array.from({ length: 10 }, (_, index) => String(342 + index).padStart(4, "0"))) {
    assert.ok([...files].some(file => file.startsWith(`${number}_`)) || RESERVED_LINEAGE_NUMBERS.includes(number),
      `lineage slot ${number} must be an assembled migration or an explicit reservation`);
  }
  assert.ok(files.has("0327_morning_brief_v4.sql"));
  assert.equal(verifyCurrentLineage(MIGRATION_DIR).maxNumber, liveMigrationMaximum());
});

test("rejects duplicate migration numbers", () => {
  const directory = fixture({ "0018_another_branch.sql": "select 1;" });
  try {
    assert.throws(() => verifyCurrentLineage(directory), /duplicate migration number 0018/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects the retired agent job ledger", () => {
  const directory = fixture({
    "0036_new_delta.sql": "create table if not exists atum.agent_turn_jobs (id uuid);",
  });
  try {
    assert.throws(() => verifyCurrentLineage(directory), /agent_turn_jobs ledger reintroduced/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects the retired Troly agent dispatch model", () => {
  const directory = fixture({
    "0036_new_delta.sql": "create table atum.agent_dispatch_config (id boolean);",
  });
  try {
    assert.throws(() => verifyCurrentLineage(directory), /Troly agent dispatch model reintroduced/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects a parallel memory app principal registry", () => {
  const directory = fixture({
    "0036_parallel_memory_principal.sql": "create table atum.memory_app_principals (id uuid);",
  });
  try {
    assert.throws(() => verifyCurrentLineage(directory), /parallel memory app principal registry reintroduced/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

for (const [name, sql, expected] of [
  [
    "current grant view",
    "create view atum.current_app_memory_grants as select 1;",
    /parallel current memory grant view reintroduced/,
  ],
  [
    "turn context ledger",
    "create table atum.memory_turn_contexts (id uuid);",
    /parallel memory turn context ledger reintroduced/,
  ],
  [
    "context release ledger",
    "create table atum.memory_context_releases (id uuid);",
    /parallel memory context release ledger reintroduced/,
  ],
  [
    "context required flag",
    "alter table atum.specialist_turn_jobs add column memory_context_required boolean;",
    /retired memory context required flag reintroduced/,
  ],
]) {
  test(`rejects the retired R4 ${name}`, () => {
    const directory = fixture({ "0036_retired_r4_shape.sql": sql });
    try {
      assert.throws(() => verifyCurrentLineage(directory), expected);
    } finally {
      rmSync(directory, { recursive: true, force: true });
    }
  });
}

test("rejects a second canonical declaration hidden behind if not exists", () => {
  const directory = fixture({
    "0036_duplicate_registry.sql": "create table if not exists atum.apps (id uuid);",
  });
  try {
    assert.throws(() => verifyCurrentLineage(directory), /canonical declaration for atum\.apps; found 2/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects a retired Phase migration filename", () => {
  const directory = fixture(
    { "0022_phase3_pairwise_identity.sql": "select 1;" },
    ["0022_nhan_duyen_policy.sql"],
  );
  try {
    assert.throws(() => verifyCurrentLineage(directory), /retired Phase migration reintroduced/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects a missing canonical migration", () => {
  const directory = fixture({}, ["0016_app_integration_kernel.sql"]);
  try {
    assert.throws(() => verifyCurrentLineage(directory), /missing canonical migration/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects a surprise jump above the canonical maximum", () => {
  const directory = fixture({ "0040_unallocated_delta.sql": "select 1;" });
  try {
    assert.throws(
      () => verifyCurrentLineage(directory),
      /non-contiguous canonical lineage: missing migration 0036 below maximum 0040/,
    );
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits an issued later migration while intermediate allocated lanes remain absent", () => {
  const directory = fixture({
    "0036_app_conversation_subject_binding.sql": "select 1;",
    "0037_anonymous_conversation_participant_binding.sql": "select 1;",
    "0038_platform_memory_authority.sql": "select 1;",
    "0042_andy_canary_authority.sql": "select 1;",
  });
  try {
    const result = verifyCurrentLineage(directory);
    assert.equal(result.maxNumber, "0042");
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits a later migration while allocated 0045 remains absent", () => {
  const directory = fixture({
    "0036_app_conversation_subject_binding.sql": "select 1;",
    "0037_anonymous_conversation_participant_binding.sql": "select 1;",
    "0038_platform_memory_authority.sql": "select 1;",
    "0039_agent_session_foundations.sql": "select 1;",
    "0040_agent_requests_and_grants.sql": "select 1;",
    "0041_agent_runtime_control.sql": "select 1;",
    "0042_andy_canary_authority.sql": "select 1;",
    "0043_andy_canary_render_authority.sql": "select 1;",
    "0044_memory_origin_projection.sql": "select 1;",
    "0046_later_allocated_work.sql": "select 1;",
  });
  try {
    const result = verifyCurrentLineage(directory);
    assert.equal(result.maxNumber, "0046");
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects a rename of an already shipped migration", () => {
  const directory = fixture(
    { "0031_repair_device_pairing.sql": "select 1;" },
    ["0031_repair_device_repairing.sql"],
  );
  try {
    assert.throws(() => verifyCurrentLineage(directory), /missing canonical migration: 0031_repair_device_repairing\.sql/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits allocated 0156 while independent 0154 and 0155 remain unmerged", () => {
  const through0153 = Object.fromEntries(Array.from({ length: 153 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...through0153, "0156_matrix_mas_lock_propagation.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0156");
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0154"));
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0155"));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits company custody0173 above the issued owner-reader and room migrations", () => {
  const issued = Object.fromEntries(Array.from({ length: 172 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0173_company_service_custody.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0173");
    assert.ok(!RESERVED_LINEAGE_NUMBERS.includes("0169"));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits the trial expiry repair 0183 while 0174–0176 and 0178–0182 stay issued elsewhere", () => {
  const issued = Object.fromEntries(Array.from({ length: 173 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0177_human_matrix_users.sql": "select 1;", "0183_cloud_trial_expiry.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0183");
    for (let number = 174; number <= 182; number += 1) if (number !== 177) assert.ok(RESERVED_LINEAGE_NUMBERS.includes(`0${number}`));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits the pet seed precedence repair 0188 while 0184–0187 stay issued elsewhere", () => {
  const issued = Object.fromEntries(Array.from({ length: 173 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0177_human_matrix_users.sql": "select 1;", "0183_cloud_trial_expiry.sql": "select 1;",
    "0188_matrix_pet_seed_precedence.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0188");
    for (const reserved of ["0184", "0185", "0186", "0187"]) assert.ok(RESERVED_LINEAGE_NUMBERS.includes(reserved));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits people's Matrix users 0177 while Company's 0174–0176 remain unmerged", () => {
  const issued = Object.fromEntries(Array.from({ length: 173 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0177_human_matrix_users.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0177");
    for (const reserved of ["0174", "0175", "0176"]) assert.ok(RESERVED_LINEAGE_NUMBERS.includes(reserved));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits S1 authority 0179–0182 while 0174–0176 and 0178 stay issued elsewhere", () => {
  const issued = Object.fromEntries(Array.from({ length: 173 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0177_human_matrix_users.sql": "select 1;", "0179_cloud_answering_mode.sql": "select 1;", "0180_device_services.sql": "select 1;",
    "0181_cloud_occurrences.sql": "select 1;", "0182_cloud_agent_home.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0182");
    for (const reserved of ["0174", "0175", "0176", "0178"]) assert.ok(RESERVED_LINEAGE_NUMBERS.includes(reserved));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits 0.20's 0212-0213 below the 0214 hotfix that production applied first", () => {
  const issued = Object.fromEntries(Array.from({ length: 214 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture(issued);
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0214");
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits service-status 0219 while Jev group relevance 0218 remains unmerged", () => {
  const through0217 = Object.fromEntries(Array.from({ length: 217 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...through0217, "0219_agent_service_status_cursors.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0219");
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0218"));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("rejects reallocating a retired lineage gap number", () => {
  const directory = fixture({ "0010_backfilled_gap.sql": "select 1;" });
  try {
    assert.throws(() => verifyCurrentLineage(directory), /unpinned migration inside shipped lineage: 0010_backfilled_gap\.sql/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits the assembled 0242/0243 chain above the C1 providers and rejects any later gap", () => {
  const issued = Object.fromEntries(Array.from({ length: 241 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued,
    "0242_managed_model_lineup_policy.sql": "select 1;",
    "0243_busy_needs_live_term.sql": "select 1;" });
  try {
    assert.ok(!RESERVED_LINEAGE_NUMBERS.includes("0242"));
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0243");
    writeFileSync(path.join(directory, "0245_future_delta.sql"), "select 1;");
    assert.throws(() => verifyCurrentLineage(directory), /missing migration 0244/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits hotfix-reserve migrations (0290-0299) above the main sequence without its numbers, and keeps the main sequence exact", () => {
  const issued = Object.fromEntries(Array.from({ length: 241 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0242_managed_model_lineup_policy.sql": "select 1;",
    "0243_busy_needs_live_term.sql": "select 1;", "0290_google_full_power.sql": "select 1;" });
  try {
    assert.deepEqual({ ...HOTFIX_LINEAGE_RANGE }, { first: "0290", last: "0299" });
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0290");
    // Nothing inside the reserve has to be contiguous.
    writeFileSync(path.join(directory, "0295_second_hotfix.sql"), "select 1;");
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0295");
    // The main sequence below it still may not jump: 0245 without 0244 fails even with hotfixes present.
    writeFileSync(path.join(directory, "0245_future_delta.sql"), "select 1;");
    assert.throws(() => verifyCurrentLineage(directory), /missing migration 0244/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("a number just above the hotfix reserve is not part of it", () => {
  const issued = Object.fromEntries(Array.from({ length: 241 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0242_managed_model_lineup_policy.sql": "select 1;",
    "0243_busy_needs_live_term.sql": "select 1;", "0300_not_a_hotfix.sql": "select 1;" });
  try {
    assert.throws(() => verifyCurrentLineage(directory), /missing migration 0244/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits the main sequence to resume at 0300 after issued 0288-0289 and the hotfix reserve", () => {
  const issued = Object.fromEntries(Array.from({ length: 287 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0300_agent_home_unledgered_publication.sql": "select 1;" });
  try {
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0288"));
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0289"));
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0300");
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits agent placement at 0302 while the concurrent 0301 allocation is reserved", () => {
  const issued = Object.fromEntries(Array.from({ length: 287 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued,
    "0300_agent_home_unledgered_publication.sql": "select 1;",
    "0302_agent_placement_connection_platform.sql": "select 1;" });
  try {
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0301"));
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0302");
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits morning brief v4 at 0327 while company AI and board allocations stay reserved", () => {
  const issued = Object.fromEntries(Array.from({ length: 319 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  for (let number = 290; number <= 299; number += 1) {
    delete issued[`${String(number).padStart(4, "0")}_issued_delta.sql`];
  }
  for (const reserved of RESERVED_LINEAGE_NUMBERS) delete issued[`${reserved}_issued_delta.sql`];
  const directory = fixture({ ...issued, "0327_morning_brief_v4.sql": "select 1;" });
  try {
    for (const reserved of ["0320", "0321", "0322", "0323", "0324", "0325", "0326"]) {
      assert.ok(RESERVED_LINEAGE_NUMBERS.includes(reserved));
    }
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0327");
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("permits the six-plan boundary above reserved cloud migrations but rejects an unallocated gap", () => {
  const issued = Object.fromEntries(Array.from({ length: 193 - 35 }, (_, index) =>
    [`${String(index + 36).padStart(4, "0")}_issued_delta.sql`, "select 1;"]));
  const directory = fixture({ ...issued, "0200_group_cap.sql": "select 1;" });
  try {
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0200");
    // The centrally issued Store predecessors may be absent when BYO lands.
    writeFileSync(path.join(directory, "0203_byo_custody.sql"), "select 1;");
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0203");
    // The pinned future pet catalog slot may stay absent when roaming authority lands.
    writeFileSync(path.join(directory, "0205_pet_roaming.sql"), "select 1;");
    assert.equal(verifyCurrentLineage(directory).maxNumber, "0205");
    const reservations = new Set(RESERVED_LINEAGE_NUMBERS);
    let gap = 206;
    while (reservations.has(String(gap).padStart(4, "0"))) gap += 1;
    writeFileSync(path.join(directory, `${String(gap + 1).padStart(4, "0")}_future_delta.sql`), "select 1;");
    assert.throws(() => verifyCurrentLineage(directory), new RegExp(`missing migration ${String(gap).padStart(4, "0")}`));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

// Anti-drift guard. The maximum canonical migration number is derived from the
// migrations directory, never pinned to a literal, so this suite fails the
// moment the script's expectations stop describing what is actually on disk.
// Before this guard existed, `EXPECTED_CANONICAL_MAX` was pinned to "0030" and
// every CI run failed at the lineage step for five consecutive migrations.
test("the shipped repository lineage satisfies its own checker", () => {
  const canonicalOnDisk = canonicalMigrationFiles();
  const result = verifyCurrentLineage(MIGRATION_DIR);
  assert.equal(result.migrationCount, canonicalOnDisk.length);
  assert.equal(
    result.maxNumber,
    canonicalOnDisk.at(-1).slice(0, 4),
    "derived maximum must equal the real canonical directory maximum",
  );
});

test("tracks company avatar 0317 below the merged live migration maximum", () => {
  assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0316"), "agent sweep holds 0316");
  assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0317"), "merged company avatar carries 0317");
  assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0318"), "the merged look pack carries 0318");
  const files = new Set(readdirSync(MIGRATION_DIR));
  assert.ok(files.has("0317_company_avatar.sql"));
  assert.ok(files.has("0327_morning_brief_v4.sql"));
  assert.ok(files.has("0329_company_reader_controller_facts.sql"));
  assert.ok(files.has("0334_company_verified_event_facts.sql"));
  assert.equal(verifyCurrentLineage(MIGRATION_DIR).maxNumber, liveMigrationMaximum());
});

test("assembles the ordered platform train through private CoS erasure at 0404", () => {
  const files = new Set(readdirSync(MIGRATION_DIR));
  assert.ok(files.has("0342_agent_source_registry.sql"));
  assert.ok(files.has("0343_company_board_welcome.sql"));
  assert.ok(files.has("0344_team_space_room_mentions.sql"));
  assert.ok(files.has("0348_company_board_live_revision.sql"));
  assert.ok(files.has("0349_bot_api_storage_sweeper.sql"));
  assert.ok(files.has("0350_bot_api_webhook_app_origins.sql"));
  assert.ok(files.has("0351_company_board_v11_platform.sql"));
  assert.ok(files.has("0352_agent_home_generation_sync.sql"));
  assert.ok(files.has("0353_occurrence_outcome_contract.sql"));
  assert.ok(files.has("0354_team_space_collection_recovery.sql"));
  assert.ok(files.has("0355_company_board_rest_reads.sql"));
  assert.ok(files.has("0360_company_starter_grant.sql"));
  assert.ok(files.has("0361_default_execution_policies.sql"));
  assert.ok(files.has("0362_morning_brief_investigate_first.sql"));
  assert.ok(files.has("0364_d1_cloud_periodic_checkpoints.sql"));
  assert.ok(files.has("0365_d1_slow_failover.sql"));
  assert.ok(files.has("0366_cloud_model_limits_64k_140k.sql"));
  assert.ok(files.has("0367_team_space_email_invitations.sql"));
  assert.ok(files.has("0368_company_space_onboarding.sql"));
  assert.ok(files.has("0369_company_wallet_checkout.sql"));
  assert.ok(files.has("0370_company_ai_bound_room_observation.sql"));
  assert.ok(files.has("0378_scheduled_job_projection.sql"));
  assert.ok(files.has("0380_durable_external_job_provider.sql"));
  assert.ok(files.has("0381_native_sweep_jobs.sql"));
  assert.ok(files.has("0382_native_sweep_recovery.sql"));
  assert.ok(files.has("0384_mac_job_fire.sql"));
  assert.ok(files.has("0385_native_sweep_arm_liveness.sql"));
  assert.ok(files.has("0387_mac_job_publication_expiry.sql"));
  assert.ok(files.has("0388_company_ai_identity_recovery.sql"));
  assert.ok(files.has("0389_company_principal_invitations.sql"));
  assert.ok(files.has("0390_company_starter_operator_grants.sql"));
  assert.ok(files.has("0391_company_session_rotation_keep.sql"));
  assert.ok(files.has("0392_company_member_fund.sql"));
  assert.ok(files.has("0393_usage_billing.sql"));
  assert.ok(files.has("0394_cloud_compute_billing.sql"));
  assert.ok(files.has("0395_company_private_cos.sql"));
  assert.ok(files.has("0404_company_private_cos_erasure.sql"));
  assert.ok(files.has("0397_company_verified_sender_read_only.sql"));
  assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0396"), "abandoned erasure allocation stays reserved");
  assert.ok(files.has("0398_company_ai_rotation_state.sql"));
  assert.ok(!RESERVED_LINEAGE_NUMBERS.includes("0398"), "0398 is the CoS rotation state migration, no longer reserved");
  assert.ok(!RESERVED_LINEAGE_NUMBERS.includes("0395"), "0395 is the T5 private CoS migration, no longer reserved");
  assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0377"), "abandoned T5 allocation 0377 returns to reserve");
  for (const number of ["0356", "0357", "0358", "0359"])
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number), `${number} must stay reserved`);
  for (const number of ["0363"])
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number), `${number} must stay reserved`);
  for (const number of ["0371", "0372", "0373", "0374", "0375", "0376", "0379", "0383", "0386"])
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number), `${number} must stay reserved`);
  assert.ok(files.has("0399_company_ai_gateway_grants.sql"));
  assert.ok(!RESERVED_LINEAGE_NUMBERS.includes("0398"), "0398 is the CoS rotation state fix, no longer reserved");
  assert.ok(files.has("0400_bot_panel_launch.sql"));
  assert.ok(files.has("0401_team_space_direct_channel_members.sql"));
  assert.ok(files.has("0402_team_space_channel_membership_policy.sql"));
  assert.ok(files.has("0403_bot_panel_launch_version_scope.sql"));
  assert.ok(files.has("0404_company_private_cos_erasure.sql"));
  assert.ok(files.has("0405_alias_directory_contacts.sql"));
  assert.ok(!RESERVED_LINEAGE_NUMBERS.includes("0404"), "0404 is the private CoS erasure, no longer reserved");
  assert.ok(!RESERVED_LINEAGE_NUMBERS.includes("0405"), "0405 is alias directory contacts, no longer reserved");
  assert.ok(files.has("0406_team_space_invite_member_policy.sql"));
  assert.ok(files.has("0407_weekly_roundup.sql"));
  assert.ok(!RESERVED_LINEAGE_NUMBERS.includes("0407"), "0407 is the weekly roundup, no longer reserved");
  assert.ok(files.has("0408_team_space_email_invite_delivery.sql"));
  assert.ok(files.has("0409_company_direct_member_add.sql"));
  assert.ok(files.has("0410_ses_invite_mail_feedback.sql"));
  assert.ok(files.has("0411_bot_panel_chat_identity.sql"));
  assert.ok(files.has("0412_company_ai_controller_auth.sql"));
  assert.ok(files.has("0413_autocomplete_claim_bound_to_initiation.sql"));
  assert.ok(files.has("0414_redeem_personal_invite_block_and_mode.sql"));
  assert.ok(files.has("0415_app_panel.sql"));
  assert.ok(files.has("0416_google_identity_pin.sql"));
  assert.equal(verifyCurrentLineage(MIGRATION_DIR).maxNumber, liveMigrationMaximum());
});

test("every pinned migration still exists on disk under its pinned name", () => {
  const onDisk = new Set(readdirSync(MIGRATION_DIR).filter((file) => file.endsWith(".sql")));
  for (const pinned of PINNED_MIGRATIONS) {
    assert.ok(onDisk.has(pinned), `pinned migration no longer on disk: ${pinned}`);
  }
});

test("the pinned lineage is internally consistent", () => {
  assert.deepEqual(PINNED_MIGRATIONS, [...FOUNDATION_MIGRATIONS, ...REQUIRED_MIGRATIONS]);
  const numbers = PINNED_MIGRATIONS.map((file) => file.slice(0, 4));
  assert.equal(new Set(numbers).size, numbers.length, "pinned lineage must not repeat a number");
  assert.deepEqual([...numbers].sort(), numbers, "pinned lineage must be declared in ascending order");
  for (const gap of KNOWN_LINEAGE_GAPS) {
    assert.ok(!numbers.includes(gap), `declared gap ${gap} must not also be pinned`);
  }
  assert.equal(new Set(RESERVED_LINEAGE_NUMBERS).size, RESERVED_LINEAGE_NUMBERS.length);
  for (const reserved of RESERVED_LINEAGE_NUMBERS) {
    assert.match(reserved, /^\d{4}$/);
    assert.ok(!numbers.includes(reserved), `reserved migration ${reserved} must not already be pinned`);
    assert.ok(!KNOWN_LINEAGE_GAPS.includes(reserved), `reserved migration ${reserved} must not be a retired gap`);
  }
});

test("the complete Company AI and board Release B migration manifest stays reserved", () => {
  for (const number of ["0320", "0321", "0322", "0323", "0324", "0325", "0326"]) {
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number), `${number} must remain reserved until its owner lands it`);
  }
});

test("assembled post-0341 migrations are no longer reservations", () => {
  const assembled = ["0342", "0343", "0344", "0348", "0349", "0350", "0351"];
  const files = new Set(readdirSync(MIGRATION_DIR));
  for (const number of assembled) {
    assert.ok(!RESERVED_LINEAGE_NUMBERS.includes(number), `${number} must not remain reserved`);
    assert.ok([...files].some((file) => file.startsWith(`${number}_`)), `${number} must exist on disk`);
  }
  for (const number of ["0345", "0346", "0347"]) {
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number), `${number} must remain reserved`);
  }
});


test("company Store assembly recognizes issued migrations and preserves future allocations", () => {
  for (const file of ["0417_cron_run_history_retention.sql", "0419_company_ai_channel_roster.sql", "0420_company_store_payer.sql"]) {
    assert.ok(readdirSync(MIGRATION_DIR).includes(file), `${file} must exist`);
    assert.ok(!RESERVED_LINEAGE_NUMBERS.includes(file.slice(0, 4)));
  }
  for (const number of ["0424", "0425", "0426", "0431"]) {
    assert.ok(!RESERVED_LINEAGE_NUMBERS.includes(number), `${number} is assembled, not a future reservation`);
  }
  for (const number of ["0418", "0421", "0422", "0423", "0427", "0428", "0429"]) {
    assert.ok(RESERVED_LINEAGE_NUMBERS.includes(number), `${number} remains allocated`);
  }
});

test("appending an extension cannot hide a missing predecessor", () => {
  const maximum = Number(liveMigrationMaximum());
  const issued = Object.fromEntries(Array.from({length: maximum - 35}, (_, index) =>
    [`${String(index + 36).padStart(4, '0')}_issued_delta.sql`, 'select 1;']));
  const missing = String(maximum).padStart(4, '0');
  delete issued[`${missing}_issued_delta.sql`];
  const directory = fixture({...issued, [`${String(maximum + 1).padStart(4, '0')}_extension.sql`]: 'select 1;'});
  try { assert.throws(() => verifyCurrentLineage(directory), new RegExp(`missing migration ${missing}`)); }
  finally { rmSync(directory, {recursive:true, force:true}); }
});

// 0518 must coexist with the independently owned permanent-selection allocation.
test("morning brief 0518 preserves the permanent-selection 0517 reservation", () => {
  assert.ok(RESERVED_LINEAGE_NUMBERS.includes("0517"));
  const files = canonicalMigrationFiles();
  assert.ok(files.includes("0518_morning_brief_no_source_narration.sql"));
  assert.ok(verifyCurrentLineage(MIGRATION_DIR).maxNumber >= "0518");
});
