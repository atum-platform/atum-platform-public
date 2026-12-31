import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// Shipped foundation lineage. Pinned so a rewrite, rename, or removal of an
// already-released migration fails loudly instead of silently re-basing.
export const FOUNDATION_MIGRATIONS = Object.freeze([
  "0001_atum_schema.sql",
  "0002_zalo_parity.sql",
  "0003_identity_invites.sql",
  "0004_specialist_conversations.sql",
  "0005_progress_messages.sql",
  "0006_assistant_name.sql",
  "0007_assistant_naming_governance.sql",
  "0008_chat_hardening.sql",
]);

// Numbers that were burned during the Phase-lineage retirement and are never
// reallocated. Declared explicitly so the contiguity check stays exact.
export const KNOWN_LINEAGE_GAPS = Object.freeze(["0009", "0010", "0011"]);

// Hosted-only remediation versions that predate their repository
// reconciliation. They are pinned by exact filename, participate in migration
// history matching, and are deliberately excluded from the four-digit
// canonical allocation sequence and count.
export const HOSTED_RECONCILIATION_MIGRATIONS = Object.freeze([
  "20260813140707_secure_profile_birth_data_health.sql",
]);

// Issued allocations that are expected to land later. Unlike retired gaps,
// these numbers may be absent or present. Declaring them here lets a disjoint
// later lane land without renumbering the already-issued work, while still
// rejecting every unallocated jump.
// 0086/0087 are allocated on the concurrent human-room foundation/access
// branch; assistant S2 uses 0088 without depending on group membership.
// 0082 is claimed on disk by the in-flight `feat/app-view-network-origins`
// branch; 0083 (desktop mention enqueue) was allocated past it on 2026-09-04.
// 0105–0107 are already authored on origin/feat/account-portability-commercial;
// the independent group wire repair uses 0108 without those capabilities.
// 0112 belongs to origin/codex/explicit-app-connections; group pairing uses 0113.
// 0120–0123 are allocated on origin/feat/atum-store; account preferences uses 0124.
// 0154 remains ID's opaque-ID/alias work; 0155 remains DA's retire lock-order fix.
// MAS lock propagation uses 0156 without requiring either disjoint checkpoint.
// Owner-reader0169/0172, Company rooms0170 and Store pets0171 are canonical.
// Company service custody appends0173 after owner-reader verification.
// 0174–0176 are authored on origin/feat/company-funded-project-turn; people's Matrix
// user IDs for the alias directory use 0177 without depending on them. 0178 is S1 WS-5's and
// 0179–0182 are S1 WS-1's (origin/feat/s1-ws1-authority). The cloud trial expiry repair uses
// 0183 without any of them. 0184 is origin/feat/drive-open's, 0185 the app bots'
// (origin/feat/app-bots-platform), 0186 their fallback F1's and 0187 official accounts'
// (origin/feat/founder-official-accounts, PR #449); the pet seed precedence repair uses 0188.
// 0189 is the pet rounds-left ceiling (#456); the operator refund path (ST11, ledger
// claw-back and top-up refunds, PR #459) uses 0190 and the legacy desktop checkout retirement
// (PR #463) 0191. 0192 is the assistant name rules (feat/assistant-name-rules). The
// hatch-credit delivery fix (fix/hatch-credit-delivery) uses 0193 and is applied after them.
// Cloud plan/addendum reserves 0194–0199; 0200–0209 belong to the six parallel plans.
// 0200 is Plan 1 Groups slice 8's room turn cap and chain binding.
// 0201 remains Plan 2 ST-3 when grants need Supabase; 0202 is Plan 2's landed
// ST-7 retirement source; 0203 is Plan 6 BYO custody. All stay reserved so
// independently assembled migrations may still be absent from another branch.
// 0206 is Plan 1 Groups paused-notice publication authority; 0207 and 0208 have
// landed, and 0209 is Plan 7's claimed agent-conversation readiness projection.
// 0204 is Plan 3 PT-14 (owner-gated fifth pet); 0205 is the claimed PT-8 roaming authority.
// 0212 (plain agent rooms trust) and 0213 (agent instructions write-back) are 0.20's and are
// canonical; the cloud lease local-mode guard 0214 was applied to production before them, on
// 2026-10-10, as a hotfix that does not depend on them. 0215 is the per-agent cloud admission
// bound and its `busy` refusal; 0216 narrows active execution status, 0217 closes unbilled
// settlement at the held ceiling, Jev group relevance owns 0218 (PR #555), and failover
// step B follows it as 0219. Agent profiles/photos/tasks use 0220–0222; Moon's explicit
// linked-history disclosure transition is 0223, H-F is 0224, Team Space company
// Drive files follow as 0225, H-M managed-model authority follows as 0226, and
// Team Space project source enrollment follows as 0227, and its separately
// the execution-status clock repair owns 0228, and the separately custodied
// hosted project reader follows as 0229.
// 0233 is the mobile agent lifecycle (origin/feat/mobile-assistant-lifecycle). 0234 is the cloud paid-access
// funding repair (R11) and 0235 the rotation-safe leases (R2); both are real files here, so they are not
// reserved. 0236 (R7 cloud health), 0237 (R3 Mac invocation requeue), 0238 (R5 F1 hardening) and 0239
// (R3 cloud requeue) are real files here. C1 access and Google append at 0240/0241,
// LU-R1's managed-model policy is 0242, and R8's live-term busy fix is 0243. LA10's canonical room
// lookup is 0244, principal-aware agent memory is 0245, cloud sign-up is 0246 and the owner time zone
// is 0247. 0248 is held by the company-workspace branch (PR #628) and stays reserved until it lands;
// the model-choice/1.3 destination record is 0249. 0250/0252/0253 contain routines; 0251 opens
// the line-up on cloud (dispatch aliases); 0254 remains reserved for the owner reader. The chat-view
// session fence is 0255. Agent-home claim liveness is0256; requeue0257; onboarding0258; privacy0259;
// first-value delivery0260; primary naming0261. 0272 is the independently reviewed
// managed-brain generation lane and remains source/production-held while the
// functionally independent morning-brief repair lands as0273. The real0274 and0275
// migrations are assembled before Team Space's0276 through0279 authority sequence.
// Agent-home 2.1 slice 1 authority lands as0280; its publication worker follows as0281;
// Team Space A1/A2 follows independently as0282; browser import is0283; agent-home slice-1 completion
// is0284; cloud-group/1 platform authority is0285; Team Space conversation room lifecycle is0286;
// generic app Start-chat arbitration follows them as 0287.
// The hotfix maximum remains0290. 0288 and 0289 are held by platform PRs #671 and #673; 0301 by #675; the agent-home notice lane (0300) and agent placement
// (0302-0304) are present, 0305 by web W1 and 0306 by the default-model lane. Team Space open creation is 0307 and the
// cloud seat count for the seats alarm 0308 (launch capacity, 2026-10-25). App-bot failure visibility (resolve not_charged, raw failure codes) is 0309.
// 0316 is the merged built-in follow-up sweep, 0317 is the merged company-avatar
// authority, 0318 is the merged Look Pack lane, and the merged Bot API live-canary
// correction uses 0319. Company AI Release B owns 0320-0323, the company-board
// continuation owns 0324-0326, and morning-brief v4 is 0327. The sweep warm-up is 0328 and the
// company-board reader facts (feat/company-board-p1) hold 0329; the canonical agent-room bind is
// 0330, pets (PR #709) holds the still-reserved 0331, and the agent-home move platform fix
// (cloud export fence + Mac->cloud pointer) is 0332. A location lane reserves 0333 and the
// company verified-events lane reserves 0334. Account-wide subscription provider connections
// (OpenCode Go custody + subscription model choice) is 0335; the ChatGPT owner-Mac relay is 0336;
// their principal-keyed direct-operator account-erasure slice is 0337, agent Team awareness follows at 0338,
// the agent-sweep claim-fairness fix is 0339, and the signed app-catalog transport-mode/default-Bot-API
// lane holds 0340. The scheduled-occurrence response repair is 0341; the assembled train then
// contains the agent-source registry at 0342, company-board welcome at 0343, Team Space room
// mentions at 0344, company-board live revision at 0348, Bot API Storage retention at 0349,
// Bot API app-origin webhook authority at 0350, Company Board 1.1 at 0351, and the
// agent-home/cloud generation synchronization repair at 0352. Occurrence outcome owns 0353;
// occurrence outcome lands at 0353 and Team Space collections/recovery at 0354;
// pending branches reserve 0356-0359; the Board REST read repair lands at 0355 and the company starter grant appends at 0360.
// default execution policies land at 0361 (#743, applied after 0362/0364/0365), the investigate-first morning brief at 0362,
// and 0363 stays an intentional gap (the model-limit lane moved to 0366 so it lands after D1).
// D1 steady-state checkpoints and observe-first failover append at 0364-0365; the model-limit
// policy appends at 0366, Team Space verified-email invitations at 0367, and company-space
// onboarding at 0368; company wallet checkout appends at 0369, and the Company AI
// bound-room observation-cycle hotfix appends at 0370. The still-open
// 0345-0347 lanes also remain reserved.
// 0371-0376 remain issued to their independent lanes; abandoned T5 allocation 0377 returns to reserve;
// scheduling N3 appends
// the native Hermes job projection at 0378, 0379 remains reserved, and N5 appends the durable
// external scheduler provider at 0380 without consuming those numbers. N6a/N6b2 append 0381-0382;
// 0383 (reliability S0) remains issued and reserved, scheduling N7 appends 0384, and the N4-N6
// review fix appends 0385. Reliability S1 retains 0386; the N7a6 F9 successor appends 0387,
// and the owner-authorized Company AI identity recovery appends 0388. company principal invitations append 0389;
// the company funding operator grants append 0390; the rotation-keep successor appends 0391; the member-to-company
// wallet transfer (CO-OPUS S4b, owner D2) appends 0392; COST-PT P1 usage billing appends 0393,
// its P3 cloud-compute settlement appends 0394, and the renumbered T5 private CoS appends 0395.
// The platform-owned erasure authority appends 0404; 0397 fixes read-only facts; 0398 keeps persisted
// Company CoS readiness aligned across healthy session rotations; 0399 repairs company gateway grants.
// 0411/0412 are in open PRs; 0413–0415 belong to the parallel security lane.
// 0416 is the Google identity pin (#808); COST-CRON-PRUNE appends 0417.
// Every other migration that now exists is removed.
// 0418 stays reserved (unused); 0419 adds the task-scoped CoS roster.
// 0424 handles and 0425/0426 cloud-only policy are assembled on main (PRs #821/#822).
// 0430 is the independently allocated local private-CoS repair (owner 2026-11-09).
// 0431 OpenRouter shelf does not depend on it.
// 0420 is Company Store; 0421 stays reserved for Store S3, 0422–0429 for COS-FP.
// 0411 is allocated to open PR #803 (panel chat link); 0412 is independent.
// 0436 is allocated to the concurrent feat/nhat-thuc-terra lane; the cloud-trial
// retirement follows it at 0437 without depending on its model-catalog bytes.
// Coordinator 2026-11-13: 0465 is the independent scheduled owner-read lane;
// platform-owned agent rate-limit preparation uses 0466 without that dependency.
// 0484 repairs fresh-cloud signup eligibility; 0483 adds the host subscription fallback marker; 0481 remains reserved.
// 0491 stays reserved for the paused agent-home-history branch (origin/fix/agent-home-history-gaps).
// 0517 is allocated to open PR #906 (feat/selection-authoritative); 0518 is independent.
// Team Space 0525/0527 and Work 0523/0524/0526/0528 are assembled.
// Work subscriptions 0529 (the plan fact and the consent record) and the ChatGPT un-carry 0530 (platform side) follow on the same lane.
// 0548 is allocated to the direct T3 MCP relay.
// C5, Mission Control, account deletion and cloud health are contiguous at 0559–0562.
// A4 device targeting (0563) and optional daily caps (0564) follow.
// Locale authority (0565) and managed image policy (0566) remain reserved.
// Admin v2 data takes 0567. 0568–0569 remain open below Apple (0570–0571). Account deletion D2/D3 follows at 0572–0575.
// IAP-2 adds Sandbox reconciliation at 0576 and Team Space Wave 1 is 0577. Team Space group-DM adoption is 0578 and company
// board execution is 0579. 0580 is reserved for the capture gateway (not merged yet); IAP-2b follows at 0581 and Team Space Wave 2 platform at 0582–0585.
// Account deletion D2 ordinary CoS schedule is 0586 and D4 commerce closeout is 0587; they renumbered from 0582/0583 when Team Space Wave 2 took those numbers.
// 0588 is the identity-forward Drive share authority (feat/identity-forward-platform-0588); 0589-0591 stay reserved for the rest of that lane. Mac choice takes 0592.
// 0594 belongs to the billing enrollment, 0595 to Mac SSH recovery, and 0596 to the native Go plan.
// 0682 is reserved for a separate migration. Personal Mac admission uses 0683.
export const RESERVED_LINEAGE_NUMBERS = Object.freeze([ "0682", "0589", "0590", "0591", "0565", "0566", "0568", "0569", "0580", "0551", "0517", "0491", "0485", "0481", "0456", "0451", "0452", "0453", "0454", "0039", "0040", "0041", "0044", "0045", "0082", "0086", "0087", "0105", "0106", "0107", "0112", "0120", "0121", "0122", "0123", "0154", "0155", "0174", "0175", "0176", "0178", "0179", "0180", "0181", "0182", "0184", "0185", "0186", "0187", "0192", "0194", "0195", "0196", "0197", "0198", "0199", "0200", "0201", "0202", "0203", "0204", "0205", "0206", "0218", "0233", "0248", "0254", "0272", "0288", "0289", "0301", "0305", "0306", "0310", "0316", "0317", "0318", "0320", "0321", "0322", "0323", "0324", "0325", "0326", "0329", "0331", "0333", "0334", "0335", "0336", "0337", "0338", "0339", "0340", "0345", "0346", "0347", "0356", "0357", "0358", "0359", "0361", "0363", "0371", "0372", "0373", "0374", "0375", "0376", "0377", "0379", "0383", "0386", "0396", "0411", "0418", "0421", "0422", "0423", "0427", "0428", "0429", "0430", "0436", "0441"]);



// 0290–0299 is the hotfix reserve: numbers issued to out-of-band production hotfixes, a lane of its own beside the main sequence. A
// migration in this range may land without the numbers between the main sequence and it (0290 is the first; 0244–0289 are still
// the main sequence's to issue), and nothing inside the range has to be contiguous. The main sequence on either side keeps the exact
// contiguity rule: a surprise jump still fails, while 0300 follows 0289 without consuming a hotfix number.
export const HOTFIX_LINEAGE_RANGE = Object.freeze({ first: "0290", last: "0299" });

export const REQUIRED_MIGRATIONS = Object.freeze([
  "0012_app_integration_security.sql",
  "0013_specialist_turn_dispatch.sql",
  "0014_memory_consent_handoffs.sql",
  "0015_action_workspace_resource_refs.sql",
  "0016_app_integration_kernel.sql",
  "0017_expose_atum_data_api.sql",
  "0018_conversation_safety_kernel.sql",
  "0019_anonymous_conversation_runtime.sql",
  "0020_anonymous_realtime_transport.sql",
  "0021_conversation_provider_kernel.sql",
  "0022_nhan_duyen_policy.sql",
  "0023_rate_limit_clock_fix.sql",
  "0024_app_registry_identity_guard.sql",
  "0025_app_trust_runtime.sql",
  "0026_specialist_invocation_ledger.sql",
  "0027_app_pairwise_identity.sql",
  "0028_memory_consent_context_binding.sql",
  "0029_action_execution_control_plane.sql",
  "0030_device_pairing_and_leases.sql",
  "0031_repair_device_repairing.sql",
  "0032_device_transport_remediation.sql",
  "0033_execution_request_signing.sql",
  "0034_device_rotation_and_authority_integrity.sql",
  "0035_memory_subject_binding.sql",
]);

// Every migration at or below this number is pinned above; anything newer is
// governed by lineage *shape* alone, so adding a migration never requires
// editing this file. The maximum is derived from disk, never hardcoded.
export const PINNED_MIGRATIONS = Object.freeze([...FOUNDATION_MIGRATIONS, ...REQUIRED_MIGRATIONS]);

const RETIRED_PHASE_MIGRATIONS = Object.freeze([
  "0012_chat_groups_runtime.sql",
  "0013_durable_agent_dispatch.sql",
  "0014_memory_consent.sql",
  "0015_slim_media.sql",
  "0016_notifications_pwa.sql",
  "0017_app_registry_expand.sql",
  "0018_app_registry_backfill.sql",
  "0019_registry_runtime_and_handoffs.sql",
  "0020_phase1_trust_spine.sql",
  "0021_phase2_invocation_kernel.sql",
  "0022_phase3_pairwise_identity.sql",
  "0023_phase4_introduction_state.sql",
  "0024_phase4_consent_context.sql",
  "0025_phase5_reference_app.sql",
]);

const CANONICAL_DECLARATIONS = Object.freeze([
  ["atum.apps", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.apps\s*\(/gi],
  ["atum.app_versions", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_versions\s*\(/gi],
  ["atum.app_trust_events", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_trust_events\s*\(/gi],
  ["atum.app_service_credentials", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_service_credentials\s*\(/gi],
  ["atum.specialist_turn_jobs", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.specialist_turn_jobs\s*\(/gi],
  ["atum.app_memory_grants", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_memory_grants\s*\(/gi],
  ["atum.memory_accesses", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.memory_accesses\s*\(/gi],
  ["atum.specialist_handoff_packets", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.specialist_handoff_packets\s*\(/gi],
  ["atum.app_subjects", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_subjects\s*\(/gi],
  ["atum.app_installations", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_installations\s*\(/gi],
  ["atum.app_account_links", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_account_links\s*\(/gi],
  ["atum.app_identity_bridge_windows", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_identity_bridge_windows\s*\(/gi],
  ["atum.app_identity_events", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.app_identity_events\s*\(/gi],
  ["atum.action_proposals", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.action_proposals\s*\(/gi],
  ["atum.action_executions", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.action_executions\s*\(/gi],
  ["atum.action_receipts", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.action_receipts\s*\(/gi],
  ["atum.device_pairings", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.device_pairings\s*\(/gi],
  ["atum.device_installations", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.device_installations\s*\(/gi],
  ["atum.device_credentials", /create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.device_credentials\s*\(/gi],
]);

const RETIRED_IDENTIFIERS = Object.freeze([
  [
    "Troly agent dispatch model",
    /\batum\.agent_dispatch_[a-z0-9_]+\b/i,
    "use canonical app/version trust and atum.specialist_turn_jobs primitives",
  ],
  [
    "parallel memory app principal registry",
    /\batum\.memory_app_principals\b/i,
    "bind the canonical memory tables to app/version/installation identity",
  ],
  [
    "parallel current memory grant view",
    /\batum\.current_app_memory_grants\b/i,
    "keep the canonical mutable atum.app_memory_grants row",
  ],
  [
    "parallel memory turn context ledger",
    /\batum\.memory_turn_contexts\b/i,
    "keep context truth on atum.specialist_turn_jobs.context_snapshot",
  ],
  [
    "parallel memory context release ledger",
    /\batum\.memory_context_releases\b/i,
    "keep disclosure evidence on atum.memory_accesses",
  ],
  [
    "retired memory context required flag",
    /\bmemory_context_required\b/i,
    "use the canonical null-tolerant consent fences",
  ],
]);

function invariant(condition, message) {
  if (!condition) throw new Error(message);
}
export function verifyCurrentLineage(migrationDir) {
  const files = readdirSync(migrationDir)
    .filter((file) => file.endsWith(".sql"))
    .sort();
  invariant(files.length > 0, "no SQL migrations found");

  for (const reconciliation of HOSTED_RECONCILIATION_MIGRATIONS) {
    invariant(
      files.includes(reconciliation),
      `missing hosted reconciliation migration: ${reconciliation}`,
    );
  }
  const reconciliationSet = new Set(HOSTED_RECONCILIATION_MIGRATIONS);
  const canonicalFiles = files.filter((file) => !reconciliationSet.has(file));

  const byNumber = new Map();
  for (const file of canonicalFiles) {
    const match = /^(\d{4})_[a-z0-9_]+\.sql$/.exec(file);
    invariant(match, `invalid migration filename: ${file}`);
    const number = match[1];
    const existing = byNumber.get(number);
    invariant(!existing, `duplicate migration number ${number}: ${existing}, ${file}`);
    byNumber.set(number, file);
  }

  for (const retired of RETIRED_PHASE_MIGRATIONS) {
    invariant(!files.includes(retired), `retired Phase migration reintroduced: ${retired}`);
  }
  for (const required of PINNED_MIGRATIONS) {
    invariant(files.includes(required), `missing canonical migration: ${required}`);
  }

  // Shipped history is pinned exactly: no shipped migration may disappear or be
  // renamed, and no new file may be smuggled into an already-released number.
  const pinnedByNumber = new Map(PINNED_MIGRATIONS.map((file) => [file.slice(0, 4), file]));
  const pinnedMaxNumber = [...pinnedByNumber.keys()].sort().at(-1);
  for (const [number, file] of byNumber) {
    if (number > pinnedMaxNumber) continue;
    const pinned = pinnedByNumber.get(number);
    invariant(
      pinned === file,
      pinned
        ? `shipped migration ${number} changed identity: expected ${pinned}, found ${file}`
        : `unpinned migration inside shipped lineage: ${file}`,
    );
  }

  const sql = files
    .map((file) => readFileSync(path.join(migrationDir, file), "utf8"))
    .join("\n");
  invariant(
    !/create\s+table\s+(?:if\s+not\s+exists\s+)?atum\.agent_turn_jobs\s*\(/i.test(sql),
    "retired atum.agent_turn_jobs ledger reintroduced; extend atum.specialist_turn_jobs",
  );
  for (const [name, pattern, replacement] of RETIRED_IDENTIFIERS) {
    invariant(!pattern.test(sql), `retired ${name} reintroduced; ${replacement}`);
  }

  for (const [name, pattern] of CANONICAL_DECLARATIONS) {
    const count = [...sql.matchAll(pattern)].length;
    invariant(count === 1, `expected exactly one canonical declaration for ${name}; found ${count}`);
  }

  // Protected media owns 0507; video consent now stacks at 0508. Both use
  // the same duplicate-number and dense-lineage checks as other new migrations.
  // The maximum is derived from disk rather than pinned to a literal, so adding
  // a migration can never make this check stale. The "unexpected lineage
  // change" intent is preserved by the shape invariant below: the numbering
  // must stay dense from the first migration to the derived maximum, with the
  // only holes being the explicitly declared retirement gaps. A rewrite, a
  // removal, or a surprise jump therefore still fails.
  const numbers = [...byNumber.keys()].sort();
  const maxNumber = numbers.at(-1);
  invariant(
    maxNumber >= pinnedMaxNumber,
    `canonical lineage regressed to ${maxNumber}; shipped lineage already reaches ${pinnedMaxNumber}`,
  );

  const present = new Set(numbers);
  const gaps = new Set(KNOWN_LINEAGE_GAPS);
  const reservations = new Set(RESERVED_LINEAGE_NUMBERS);
  const inHotfixRange = (number) => number >= HOTFIX_LINEAGE_RANGE.first && number <= HOTFIX_LINEAGE_RANGE.last;
  const mainMax = numbers.filter((number) => !inHotfixRange(number)).at(-1);
  for (let candidate = Number(numbers[0]); candidate <= Number(mainMax); candidate += 1) {
    const number = String(candidate).padStart(4, "0");
    if (inHotfixRange(number)) continue;
    if (present.has(number) || gaps.has(number) || reservations.has(number)) continue;
    invariant(
      false,
      `non-contiguous canonical lineage: missing migration ${number} below maximum ${maxNumber}`,
    );
  }
  for (const gap of gaps) {
    invariant(
      !present.has(gap),
      `retired lineage number ${gap} reallocated by ${byNumber.get(gap)}`,
    );
  }

  return { migrationCount: canonicalFiles.length, maxNumber, pinnedMaxNumber };
}

const invokedPath = process.argv[1] ? path.resolve(process.argv[1]) : null;
if (invokedPath === fileURLToPath(import.meta.url)) {
  const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
  const migrationDir = path.join(repositoryRoot, "supabase", "migrations");
  const result = verifyCurrentLineage(migrationDir);
  process.stdout.write(`LINEAGE_OK migrations=${result.migrationCount} max=${result.maxNumber}\n`);
}
