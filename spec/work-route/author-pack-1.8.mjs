#!/usr/bin/env node
// Author or --check the additive spec/work-route/v1.8 pack (Phase 2 Company Work
// 11 device-services operations + versioned Personal acceptance floor refusal)
// after building @atum/protocol and authoring spec/company-work/v1.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import * as companyWork from "../../packages/protocol/dist/esm/company-work.js";

const rootRequire = createRequire(new URL("../../package.json", import.meta.url));
const Ajv2020 = rootRequire("ajv/dist/2020");

const base = new URL("v1.7/", import.meta.url);
const companyWorkPack = new URL("../company-work/v1/", import.meta.url);
const target = new URL("v1.8/", import.meta.url);
const read = (dir, name) => readFileSync(new URL(name, dir));
const json = (value) => Buffer.from(JSON.stringify(value, null, 2) + "\n", "utf8");

const basePin = read(base, "PINNED-SHA256").toString("utf8").trim();
const companyWorkPin = read(companyWorkPack, "PINNED-SHA256").toString("utf8").trim();
const contract = JSON.parse(read(base, "contract.json").toString("utf8"));

contract.version = "1.8";
contract.base = {
  contract: "atum.work-route/1.7",
  path: "spec/work-route/v1.7",
  sha256: basePin,
  rule: "additive; all /1 through /1.7 fixtures byte-identical; adds 11 Phase 2 Company Work & Personal floor device-services operations plus Atum-Work-Floor: 1 refusal",
};
contract.row += ". Amendment 1.8: REQ-SPACE-WORK-SPLIT-01 Phase 2 Company Work host/cleanup/floor operations and fresh_acceptance_required refusal";

const ref = (name) => ({ ref: name });
const lit = (value) => ({ const: value });
const obj = (required, optional = {}) => ({ type: "object", required, optional, additional: false });
const arr = (items, min, max, extra = {}) => ({ type: "array", items, min, max, ...extra });
const anyOf = (...variants) => ({ anyOf: variants });
const nullable = (schema) => anyOf(schema, { type: "null" });

const SAFE_MAX = 9007199254740991;
const INT0 = { type: "integer", min: 0, max: SAFE_MAX };
const INT1 = { type: "integer", min: 1, max: SAFE_MAX };

// Additive directions (leave all inherited directions untouched)
contract.directions.host_to_platform_company_work = {
  forbidden_fields: [
    "workspacePath", "projectName", "threadContent", "transcript", "accountBearer", "providerKey",
    "*secret*", "*bearer*", "*authorization*", "*cookie*", "*password*",
  ],
};
contract.directions.platform_to_host_company_work = {
  forbidden_fields: [
    "privateKey", "providerKey", "accountBearer", "workspacePath", "projectName",
    "*secret*", "*bearer*", "*authorization*", "*cookie*", "*password*",
  ],
};

Object.assign(contract.types, {
  cw_sha256: { type: "string", min: 64, max: 64, pattern: "[0-9a-f]{64}" },
  cw_base64url: { type: "string", min: 1, max: 8192, pattern: "[A-Za-z0-9_-]+" },
  cw_member_ref: { type: "string", min: 43, max: 43, pattern: "[A-Za-z0-9_-]{43}" },
  cw_grant_token: { type: "string", min: 43, max: 43, pattern: "[A-Za-z0-9_-]{43}" },
  cw_signature64: { type: "string", min: 86, max: 86, pattern: "[A-Za-z0-9_-]{85}[AQgw]" },
  cw_p256_sig: { type: "string", min: 86, max: 86, pattern: "[A-Za-z0-9_-]{85}[AQgw]" },
  cw_nonce: { type: "string", min: 16, max: 128, pattern: "[A-Za-z0-9_-]{16,128}" },
  cw_rfc3339: { type: "string", min: 20, max: 27, pattern: "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?Z" },
  cw_https_origin: { type: "string", min: 10, max: 270, pattern: "https://[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](:[0-9]{1,5})?" },
  cw_opaque_id: { type: "string", min: 1, max: 256, pattern: "[A-Za-z0-9:._-]{1,256}" },
  cw_pem: { type: "string", min: 64, max: 4096, pattern: "-----BEGIN PUBLIC KEY-----\\n[A-Za-z0-9+/=\\n]+\\n-----END PUBLIC KEY-----" },
  cw_role: { enum: ["owner", "admin", "member"] },
  cw_authority: { enum: ["read", "reply", "approve"] },
  cw_enabled_kind: { enum: ["Reply", "Deny", "Stop"] },
  cw_designation_state: { enum: ["active", "suspended", "released", "abandoned", "erased"] },
  cw_suspend_reason: { enum: ["work_off", "custodian_lost", "company_closed"] },
  cw_funding_state: { enum: ["available", "unavailable", "at_limit"] },
  cw_host_proof_op: {
    enum: [
      "company_work_host_statement_set",
      "company_work_host_sync",
      "company_work_ticket_redeem",
      "company_work_ticket_settle",
      "company_work_run_open",
      "company_work_run_close",
    ],
  },
  cw_host_reported_outcome: {
    enum: ["started", "queued", "denied", "stopped", "already_resolved", "not_executed", "failed", "unknown"],
  },
  cw_designation_epoch_ref: obj({ id: ref("uuid"), epoch: INT1 }),
  cw_host_proof_payload: obj({
    op: ref("cw_host_proof_op"),
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    designation: ref("cw_designation_epoch_ref"),
    linkEpoch: INT1,
    bodySha256: ref("cw_sha256"),
    nonce: ref("cw_nonce"),
    iat: INT0,
  }),
  cw_host_proof_envelope: obj({ proof: ref("cw_host_proof_payload"), signature: ref("cw_p256_sig") }),

  cw_floor_read_request: obj({ deviceServiceId: ref("uuid") }),
  cw_floor_read_response: obj({
    deviceServiceId: ref("uuid"),
    routeEpoch: INT1,
    minimumAcceptanceEpoch: nullable(INT1),
    acceptance: { enum: ["none", "current"] },
    cutoffPending: { type: "boolean" },
    companyHost: { type: "boolean" },
  }),
  cw_personal_floor_refusal_response: obj({
    error: lit("fresh_acceptance_required"),
    details: obj({ reason: lit("fresh_acceptance_required"), minimumAcceptanceEpoch: INT1 }),
  }),

  cw_designate_payload: obj({
    requestId: ref("uuid"),
    company: ref("uuid"),
    companyProject: ref("uuid"),
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    environmentId: ref("uuid"),
    environmentKeySha256: ref("cw_sha256"),
    workProjectId: ref("cw_opaque_id"),
    workspaceDigest: ref("cw_sha256"),
    rootDigest: ref("cw_sha256"),
    homeId: ref("uuid"),
    resume: nullable(obj({ designation: ref("uuid") })),
    custodyAttestation: lit("dedicated_account_single_project"),
    nonce: ref("cw_nonce"),
    iat: INT0,
  }),
  cw_host_designate_request: obj({ request: ref("cw_designate_payload"), signature: ref("cw_p256_sig") }),
  cw_host_designate_response: obj({
    designation: obj({
      id: ref("uuid"),
      epoch: INT1,
      agen: INT0,
      homeId: ref("uuid"),
      company: ref("uuid"),
      companyProject: ref("uuid"),
      state: lit("active"),
      memberAuthority: ref("cw_authority"),
    }),
    resumed: { type: "boolean" },
    recordedAt: ref("cw_rfc3339"),
  }),

  cw_host_statement: obj({
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    company: ref("uuid"),
    designation: ref("cw_designation_epoch_ref"),
    linkEpoch: INT1,
    environmentId: ref("uuid"),
    environmentKeyPem: ref("cw_pem"),
    endpoint: ref("cw_https_origin"),
    doorContract: lit("atum.company-work/1"),
    homeId: ref("uuid"),
    rootDigest: ref("cw_sha256"),
    profileDigest: ref("cw_sha256"),
    custodyAttestation: lit("dedicated_account_single_project"),
    issuedAt: INT0,
    expiresAt: INT0,
  }),
  cw_host_statement_set_request: obj({
    statement: ref("cw_host_statement"),
    ttlMs: { type: "integer", min: 1, max: 900000 },
    signature: ref("cw_p256_sig"),
    environmentSig: ref("cw_signature64"),
    hostProof: ref("cw_host_proof_envelope"),
  }),
  cw_host_statement_set_response: obj({
    designationId: ref("uuid"),
    designationEpoch: INT1,
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    environmentId: ref("uuid"),
    expiresAt: INT0,
    recordedAt: INT0,
  }),

  cw_host_sync_request: obj({
    linkEpoch: INT1,
    lastAppliedSeq: INT0,
    hostProof: ref("cw_host_proof_envelope"),
  }),
  cw_host_sync_response: obj({
    designation: obj({
      id: ref("uuid"),
      epoch: INT1,
      state: ref("cw_designation_state"),
      suspendReason: nullable(ref("cw_suspend_reason")),
    }),
    agen: INT0,
    switchRevision: INT0,
    fundingState: ref("cw_funding_state"),
    changes: arr(
      anyOf(
        obj({ seq: INT1, kind: lit("authority_changed"), memberRef: { type: "null" }, at: ref("cw_rfc3339") }),
        obj({ seq: INT1, kind: lit("member_erased"), memberRef: ref("cw_member_ref"), at: ref("cw_rfc3339") }),
      ),
      0,
      128,
    ),
    serverTime: INT0,
  }),

  cw_ticket_redeem_request: obj({
    ticketId: ref("uuid"),
    actionDigest: ref("cw_sha256"),
    recover: { type: "boolean" },
    hostProof: ref("cw_host_proof_envelope"),
  }),
  cw_ticket_redeem_response: obj({
    outcome: { enum: ["redeemed", "go", "abandoned"] },
    ticketId: ref("uuid"),
    actionId: ref("uuid"),
    kind: ref("cw_enabled_kind"),
    actor: obj({ ref: ref("cw_member_ref"), role: ref("cw_role"), authority: { enum: ["reply", "approve"] } }),
    redeemedAt: ref("cw_rfc3339"),
  }),

  cw_ticket_settle_request: obj({
    ticketId: ref("uuid"),
    hostReportedOutcome: ref("cw_host_reported_outcome"),
    hostReportedAt: ref("cw_rfc3339"),
    hostProof: ref("cw_host_proof_envelope"),
  }),
  cw_ticket_settle_response: obj({
    ticketId: ref("uuid"),
    settled: lit(true),
    settledAt: ref("cw_rfc3339"),
    hostReportedOutcome: ref("cw_host_reported_outcome"),
    hostReportedAt: ref("cw_rfc3339"),
  }),

  cw_run_open_request: obj({
    thread: ref("cw_opaque_id"),
    run: ref("cw_opaque_id"),
    origin: anyOf(obj({ kind: lit("ticket"), ticketId: ref("uuid") }), obj({ kind: lit("host_local") })),
    ceilingMicroProtons: INT1,
    hostProof: ref("cw_host_proof_envelope"),
  }),
  cw_run_open_response: anyOf(
    obj({ reservationId: ref("uuid"), ceilingMicroProtons: INT1, state: lit("open"), grant: ref("cw_grant_token"), grantGeneration: INT1, expiresAt: ref("cw_rfc3339") }),
    obj({ reservationId: ref("uuid"), ceilingMicroProtons: INT1, state: { enum: ["closing", "settled", "superseded"] }, grant: { type: "null" }, grantGeneration: INT1, expiresAt: ref("cw_rfc3339") }),
  ),

  cw_run_close_request: obj({
    reservationId: ref("uuid"),
    reason: { enum: ["completed", "stopped", "failed", "withdrawn", "host_shutdown"] },
    hostProof: ref("cw_host_proof_envelope"),
  }),
  cw_run_close_response: anyOf(
    obj({ reservationId: ref("uuid"), state: lit("closing"), callDeadline: ref("cw_rfc3339"), chargedMicroProtons: { type: "null" }, releasedMicroProtons: { type: "null" }, settledAt: { type: "null" } }),
    obj({ reservationId: ref("uuid"), state: lit("settled"), callDeadline: ref("cw_rfc3339"), chargedMicroProtons: INT0, releasedMicroProtons: INT0, settledAt: ref("cw_rfc3339") }),
  ),

  cw_cleanup_claim_payload: obj({
    homeId: ref("uuid"),
    designation: ref("uuid"),
    transition: INT1,
    kind: { enum: ["seal", "erase"] },
    claimant: obj({ deviceServiceId: ref("uuid"), enrollmentEpoch: INT1 }),
    nonce: ref("cw_nonce"),
    iat: INT0,
  }),
  cw_cleanup_claim_request: obj({ claim: ref("cw_cleanup_claim_payload"), signature: ref("cw_p256_sig") }),
  cw_cleanup_claim_response: anyOf(
    obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("seal"), eraseAuthorized: lit(false), state: lit("claimed"), claimedAt: ref("cw_rfc3339") }),
    obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("erase"), eraseAuthorized: lit(true), state: lit("claimed"), claimedAt: ref("cw_rfc3339") }),
  ),

  cw_cleanup_receipt_payload: anyOf(
    obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("seal"), result: lit("sealed"), digest: ref("cw_sha256"), iat: INT0 }),
    obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("erase"), result: lit("erased"), digest: ref("cw_sha256"), iat: INT0 }),
  ),
  cw_cleanup_receipt_request: obj({ receipt: ref("cw_cleanup_receipt_payload"), signature: ref("cw_p256_sig") }),
  cw_cleanup_receipt_response: anyOf(
    obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("seal"), result: lit("sealed"), custodyReleased: lit(false), dischargedTransitions: arr(INT1, 0, 0), confirmedAt: ref("cw_rfc3339") }),
    obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("erase"), result: lit("erased"), custodyReleased: lit(true), dischargedTransitions: arr(INT1, 1, SAFE_MAX, { unique: true }), confirmedAt: ref("cw_rfc3339") }),
  ),

  cw_cleanup_status_request: obj({ homeId: ref("uuid") }),
  cw_cleanup_status_response: anyOf(
    obj({ homeId: ref("uuid"), status: lit("resumable"), pendingTransition: nullable(INT1), pendingKind: nullable(lit("seal")) }),
    obj({ homeId: ref("uuid"), status: lit("erase_required"), pendingTransition: INT1, pendingKind: lit("erase") }),
    obj({ homeId: ref("uuid"), status: lit("none"), pendingTransition: { type: "null" }, pendingKind: { type: "null" } }),
  ),
});

const newMessages = {
  "floor_read.request": ["host_to_platform_company_work", "cw_floor_read_request"],
  "floor_read.response": ["platform_to_host_company_work", "cw_floor_read_response"],
  "personal_floor_refusal.response": ["platform_to_host_company_work", "cw_personal_floor_refusal_response"],
  "company_host_designate.request": ["host_to_platform_company_work", "cw_host_designate_request"],
  "company_host_designate.response": ["platform_to_host_company_work", "cw_host_designate_response"],
  "company_host_statement_set.request": ["host_to_platform_company_work", "cw_host_statement_set_request"],
  "company_host_statement_set.response": ["platform_to_host_company_work", "cw_host_statement_set_response"],
  "company_host_sync.request": ["host_to_platform_company_work", "cw_host_sync_request"],
  "company_host_sync.response": ["platform_to_host_company_work", "cw_host_sync_response"],
  "company_ticket_redeem.request": ["host_to_platform_company_work", "cw_ticket_redeem_request"],
  "company_ticket_redeem.response": ["platform_to_host_company_work", "cw_ticket_redeem_response"],
  "company_ticket_settle.request": ["host_to_platform_company_work", "cw_ticket_settle_request"],
  "company_ticket_settle.response": ["platform_to_host_company_work", "cw_ticket_settle_response"],
  "company_run_open.request": ["host_to_platform_company_work", "cw_run_open_request"],
  "company_run_open.response": ["platform_to_host_company_work", "cw_run_open_response"],
  "company_run_close.request": ["host_to_platform_company_work", "cw_run_close_request"],
  "company_run_close.response": ["platform_to_host_company_work", "cw_run_close_response"],
  "company_cleanup_claim.request": ["host_to_platform_company_work", "cw_cleanup_claim_request"],
  "company_cleanup_claim.response": ["platform_to_host_company_work", "cw_cleanup_claim_response"],
  "company_cleanup_receipt.request": ["host_to_platform_company_work", "cw_cleanup_receipt_request"],
  "company_cleanup_receipt.response": ["platform_to_host_company_work", "cw_cleanup_receipt_response"],
  "company_cleanup_status.request": ["host_to_platform_company_work", "cw_cleanup_status_request"],
  "company_cleanup_status.response": ["platform_to_host_company_work", "cw_cleanup_status_response"],
};
for (const [name, [direction, typeName]] of Object.entries(newMessages)) {
  contract.messages["work.1.8." + name] = { direction, schema: ref(typeName) };
}

for (const op of companyWork.COMPANY_WORK_HOST_PROOF_OPS) {
  const typeName = "cw_" + op.slice("company_work_".length) + "_request";
  contract.types[typeName].required.hostProof = obj({
    proof: obj({ ...contract.types.cw_host_proof_payload.required, op: lit(op) }),
    signature: ref("cw_p256_sig"),
  });
}

contract.invariants.push(
  { id: "cw_host_statement_lifetime_bounds", message: "work.1.8.company_host_statement_set.request", op: "difference_bounds", left: "statement.expiresAt", right: "statement.issuedAt", min: 1, max: 900000, required: true },
  { id: "cw_host_statement_ttl_matches", message: "work.1.8.company_host_statement_set.request", op: "eq", left: "statement.expiresAt", right: ["statement.issuedAt", "ttlMs"], offset: 0, required: true },
);

contract.semantic_rules.push(
  { id: "company_work_eleven_operations", rule: "Adds 11 device-services POST operations (work_floor_read, company_work_host_designate, company_work_host_statement_set, company_work_host_sync, company_work_ticket_redeem, company_work_ticket_settle, company_work_run_open, company_work_run_close, company_work_cleanup_claim, company_work_cleanup_receipt, company_work_cleanup_status). Existing /1 through /1.7 operations and fixtures remain byte-identical." },
  { id: "company_work_rollout_exemptions_r4_2", rule: "work_floor_read and the three cleanup operations (claim, receipt, status) are exempt from company Work rollout flag and entitlement gating (§9.5, §10.2, §20 Amendment R4-2)." },
  { id: "company_work_personal_floor_header", rule: "Atum-Work-Floor: 1 negotiates HTTP 409 fresh_acceptance_required with details.minimumAcceptanceEpoch; callers without the header keep legacy refusal bytes unchanged." },
  { id: "company_work_custody_discharge_r4_1", rule: "Only a confirmed erase receipt sets custodyReleased=true and discharges earlier superseded/historical obligations for that home; a seal receipt never releases custody (§20 Amendment R4-1)." },
);

// Load verified fixtures straight from spec/company-work/v1 so bytes stay 100% unified!
const loadCwFixture = (rel) => JSON.parse(read(companyWorkPack, rel).toString("utf8"));

const floorReadReq = loadCwFixture("fixtures/device/floor-read.request.accept.json");
const floorReadRes = loadCwFixture("fixtures/device/floor-read.response.accept.json");
const floorRefusalRes = loadCwFixture("fixtures/platform/error-fresh-acceptance-required.response.accept.json");
const desigFirstReq = loadCwFixture("fixtures/device/host-designate-first.request.accept.json");
const desigResumeReq = loadCwFixture("fixtures/device/host-designate-resume.request.accept.json");
const desigRes = loadCwFixture("fixtures/device/host-designate.response.accept.json");
const stmtSetReq = loadCwFixture("fixtures/device/host-statement-set.request.accept.json");
const stmtSetRes = loadCwFixture("fixtures/device/host-statement-set.response.accept.json");
const syncReq = loadCwFixture("fixtures/device/host-sync.request.accept.json");
const syncRes = loadCwFixture("fixtures/device/host-sync.response.accept.json");
const redeemReq = loadCwFixture("fixtures/device/ticket-redeem.request.accept.json");
const redeemRes = loadCwFixture("fixtures/device/ticket-redeem.response.accept.json");
const settleReq = loadCwFixture("fixtures/device/ticket-settle.request.accept.json");
const settleRes = loadCwFixture("fixtures/device/ticket-settle.response.accept.json");
const runOpenReq = loadCwFixture("fixtures/device/run-open.request.accept.json");
const runOpenActiveRes = loadCwFixture("fixtures/device/run-open-active.response.accept.json");
const runOpenTerminalRes = loadCwFixture("fixtures/device/run-open-terminal.response.accept.json");
const runCloseReq = loadCwFixture("fixtures/device/run-close.request.accept.json");
const runCloseSettledRes = loadCwFixture("fixtures/device/run-close-settled.response.accept.json");
const cleanupClaimSealReq = loadCwFixture("fixtures/device/cleanup-claim-seal.request.accept.json");
const cleanupClaimEraseReq = loadCwFixture("fixtures/device/cleanup-claim-erase.request.accept.json");
const cleanupClaimSealRes = loadCwFixture("fixtures/device/cleanup-claim-seal.response.accept.json");
const cleanupClaimEraseRes = loadCwFixture("fixtures/device/cleanup-claim-erase.response.accept.json");
const cleanupReceiptSealReq = loadCwFixture("fixtures/device/cleanup-receipt-seal.request.accept.json");
const cleanupReceiptEraseReq = loadCwFixture("fixtures/device/cleanup-receipt-erase.request.accept.json");
const cleanupReceiptSealRes = loadCwFixture("fixtures/device/cleanup-receipt-seal.response.accept.json");
const cleanupReceiptEraseRes = loadCwFixture("fixtures/device/cleanup-receipt-erase.response.accept.json");
const cleanupStatusReq = loadCwFixture("fixtures/device/cleanup-status.request.accept.json");
const cleanupStatusResumableRes = loadCwFixture("fixtures/device/cleanup-status-resumable.response.accept.json");
const cleanupStatusEraseRes = loadCwFixture("fixtures/device/cleanup-status-erase-required.response.accept.json");
const cleanupStatusNoneRes = loadCwFixture("fixtures/device/cleanup-status-none.response.accept.json");

const fixtures18 = {
  "floor-read.request.accept": ["floor_read.request", floorReadReq],
  "floor-read.response.accept": ["floor_read.response", floorReadRes],
  "personal-floor-refusal.response.accept": ["personal_floor_refusal.response", floorRefusalRes],
  "personal-floor-refusal-zero-epoch.response.reject": [
    "personal_floor_refusal.response",
    { error: "fresh_acceptance_required", details: { reason: "fresh_acceptance_required", minimumAcceptanceEpoch: 0 } },
    "bound",
  ],
  "company-host-designate-first.request.accept": ["company_host_designate.request", desigFirstReq],
  "company-host-designate-resume.request.accept": ["company_host_designate.request", desigResumeReq],
  "company-host-designate-forbidden-path.request.reject": [
    "company_host_designate.request",
    { ...desigFirstReq, workspacePath: "/Users/cw-bot/secret" },
    "forbidden_field",
  ],
  "company-host-designate.response.accept": ["company_host_designate.response", desigRes],
  "company-host-statement-set.request.accept": ["company_host_statement_set.request", stmtSetReq],
  "company-host-statement-set-lifetime-zero.request.reject": [
    "company_host_statement_set.request",
    { ...stmtSetReq, ttlMs: 300000, statement: { ...stmtSetReq.statement, expiresAt: stmtSetReq.statement.issuedAt } },
    "invariant",
  ],
  "company-host-statement-set-lifetime-negative.request.reject": [
    "company_host_statement_set.request",
    { ...stmtSetReq, ttlMs: 300000, statement: { ...stmtSetReq.statement, expiresAt: stmtSetReq.statement.issuedAt - 1 } },
    "invariant",
  ],
  "company-host-statement-set-lifetime-overlong.request.reject": [
    "company_host_statement_set.request",
    { ...stmtSetReq, ttlMs: 300000, statement: { ...stmtSetReq.statement, expiresAt: stmtSetReq.statement.issuedAt + 900001 } },
    "invariant",
  ],
  "company-host-statement-set-ttl-mismatch.request.reject": [
    "company_host_statement_set.request",
    { ...stmtSetReq, ttlMs: 300000 },
    "invariant",
  ],
  "company-host-statement-set.response.accept": ["company_host_statement_set.response", stmtSetRes],
  "company-host-sync.request.accept": ["company_host_sync.request", syncReq],
  "company-host-sync.response.accept": ["company_host_sync.response", syncRes],
  "company-ticket-redeem.request.accept": ["company_ticket_redeem.request", redeemReq],
  "company-ticket-redeem.response.accept": ["company_ticket_redeem.response", redeemRes],
  "company-ticket-settle.request.accept": ["company_ticket_settle.request", settleReq],
  "company-ticket-settle.response.accept": ["company_ticket_settle.response", settleRes],
  "company-run-open.request.accept": ["company_run_open.request", runOpenReq],
  "company-run-open-active.response.accept": ["company_run_open.response", runOpenActiveRes],
  "company-run-open-terminal.response.accept": ["company_run_open.response", runOpenTerminalRes],
  "company-run-close.request.accept": ["company_run_close.request", runCloseReq],
  "company-run-close-settled.response.accept": ["company_run_close.response", runCloseSettledRes],
  "company-cleanup-claim-seal.request.accept": ["company_cleanup_claim.request", cleanupClaimSealReq],
  "company-cleanup-claim-erase.request.accept": ["company_cleanup_claim.request", cleanupClaimEraseReq],
  "company-cleanup-claim-seal.response.accept": ["company_cleanup_claim.response", cleanupClaimSealRes],
  "company-cleanup-claim-erase.response.accept": ["company_cleanup_claim.response", cleanupClaimEraseRes],
  "company-cleanup-receipt-seal.request.accept": ["company_cleanup_receipt.request", cleanupReceiptSealReq],
  "company-cleanup-receipt-erase.request.accept": ["company_cleanup_receipt.request", cleanupReceiptEraseReq],
  "company-cleanup-receipt-mismatch.request.reject": [
    "company_cleanup_receipt.request",
    { ...cleanupReceiptSealReq, receipt: { ...cleanupReceiptSealReq.receipt, result: "erased" } },
    "variant",
  ],
  "company-cleanup-receipt-seal.response.accept": ["company_cleanup_receipt.response", cleanupReceiptSealRes],
  "company-cleanup-receipt-erase.response.accept": ["company_cleanup_receipt.response", cleanupReceiptEraseRes],
  "company-cleanup-receipt-seal-releases-custody.response.reject": [
    "company_cleanup_receipt.response",
    { ...cleanupReceiptSealRes, custodyReleased: true, dischargedTransitions: [2] },
    "variant",
  ],
  "company-cleanup-status.request.accept": ["company_cleanup_status.request", cleanupStatusReq],
  "company-cleanup-status-resumable.response.accept": ["company_cleanup_status.response", cleanupStatusResumableRes],
  "company-cleanup-status-erase-required.response.accept": ["company_cleanup_status.response", cleanupStatusEraseRes],
  "company-cleanup-status-none.response.accept": ["company_cleanup_status.response", cleanupStatusNoneRes],
};

const outputs = new Map();
for (const file of contract.pack_files) {
  if (!["contract.json", "README.md", "schemas.json"].includes(file)) {
    outputs.set(file, read(base, file));
  }
}
for (const [name, [message, value, violation]] of Object.entries(fixtures18)) {
  const file = `fixtures/1.8/${name}.json`;
  outputs.set(file, json(value));
  contract.fixtures.push({
    file,
    message: "work.1.8." + message,
    expect: violation ? "reject" : "accept",
    ...(violation ? { violation } : {}),
  });
}
contract.fixtures.sort((a, b) => (a.file < b.file ? -1 : a.file > b.file ? 1 : 0));

outputs.set(
  "README.md",
  Buffer.from(
    read(new URL("./", import.meta.url), "readme-1.8.md")
      .toString("utf8")
      .replace("{{BASE_PIN}}", basePin)
      .replace("{{COMPANY_WORK_PIN}}", companyWorkPin),
    "utf8",
  ),
);

const schemas = JSON.parse(read(base, "schemas.json").toString("utf8"));
const companyWork18Schemas = [
  "CompanyWorkFloorReadRequestSchema",
  "CompanyWorkFloorReadResponseSchema",
  "CompanyWorkPersonalFloorRefusalResponseSchema",
  "CompanyWorkHostDesignateRequestSchema",
  "CompanyWorkHostDesignateResponseSchema",
  "CompanyWorkHostStatementSchema",
  "CompanyWorkHostStatementSetRequestSchema",
  "CompanyWorkHostStatementSetResponseSchema",
  "CompanyWorkHostSyncRequestSchema",
  "CompanyWorkHostSyncResponseSchema",
  "CompanyWorkTicketRedeemRequestSchema",
  "CompanyWorkTicketRedeemResponseSchema",
  "CompanyWorkTicketSettleRequestSchema",
  "CompanyWorkTicketSettleResponseSchema",
  "CompanyWorkRunOpenRequestSchema",
  "CompanyWorkRunOpenResponseSchema",
  "CompanyWorkRunCloseRequestSchema",
  "CompanyWorkRunCloseResponseSchema",
  "CompanyWorkCleanupClaimRequestSchema",
  "CompanyWorkCleanupClaimResponseSchema",
  "CompanyWorkCleanupReceiptRequestSchema",
  "CompanyWorkCleanupReceiptResponseSchema",
  "CompanyWorkCleanupStatusRequestSchema",
  "CompanyWorkCleanupStatusResponseSchema",
];
// Copy the validated wire definitions, including every cross-field check. Do not
// re-export Zod here because JSON Schema generation alone drops refinements.
const shared = loadCwFixture("schemas.json");
for (const name of companyWork18Schemas) {
  assert.ok(shared[name], `missing company-work/v1 schema ${name}`);
  schemas[name] = shared[name];
}
// These are conformance scenarios, never extra fields on a client request.
schemas.CompanyWorkFloorRecoveryCaseSchema = {
  type: "object", additionalProperties: false,
  required: ["unit2Installed", "workBlockPresent", "rollout", "entitled", "ownerBearer", "op", "request", "status", "response", "newAcceptanceEpoch"],
  properties: {
    unit2Installed: lit(true), workBlockPresent: lit(false), rollout: lit(false), entitled: lit(false),
    ownerBearer: lit(true), op: lit("work_floor_read"), request: shared.CompanyWorkFloorReadRequestSchema,
    status: lit(200), response: shared.CompanyWorkFloorReadResponseSchema, newAcceptanceEpoch: lit(8),
  },
  "x-atum-invariants": [
    { id: "floor_device", op: "same", left: "request.deviceServiceId", right: "response.deviceServiceId" },
    { id: "old_epoch", op: "const_eq", left: "response.routeEpoch", value: 7 },
    { id: "recovery_floor", op: "same", left: "response.minimumAcceptanceEpoch", right: "newAcceptanceEpoch" },
    { id: "former_host", op: "const_eq", left: "response.companyHost", value: false },
  ],
};
schemas.CompanyWorkCustodyCaseSchema = {
  type: "object", additionalProperties: false,
  required: ["history", "receipt", "deviceReferencesCleared", "b1Blocked", "runsSettled", "unit1RollbackBlocked"],
  properties: {
    history: { type: "array", items: { type: "integer", minimum: 1 }, uniqueItems: true },
    receipt: shared.CompanyWorkCleanupReceiptResponseSchema, deviceReferencesCleared: { type: "boolean" },
    b1Blocked: { type: "boolean" }, runsSettled: lit(true), unit1RollbackBlocked: { type: "boolean" },
  },
  anyOf: [
    { properties: { receipt: { properties: { kind: lit("seal") }, type: "object" }, deviceReferencesCleared: lit(false), b1Blocked: lit(true), unit1RollbackBlocked: lit(true) } },
    { properties: { receipt: { properties: { kind: lit("erase") }, type: "object" }, deviceReferencesCleared: lit(true), b1Blocked: lit(false), unit1RollbackBlocked: lit(false) },
      "x-atum-invariants": [{ id: "all_home_transitions", op: "discharge_history" }] },
  ],
};
outputs.set("schemas.json", json(schemas));

// Verify EVERY 1.8 fixture against published JSON Schema 2020-12 using Ajv 2020 + x-atum-invariants!
const ajv = new Ajv2020({ strict: true, allErrors: true });
ajv.addKeyword({ keyword: "x-atum-invariants", validate: companyWork.evaluateCompanyWorkSchemaInvariants });
const messageToJsonSchema = {
  "floor_read.request": "CompanyWorkFloorReadRequestSchema",
  "floor_read.response": "CompanyWorkFloorReadResponseSchema",
  "personal_floor_refusal.response": "CompanyWorkPersonalFloorRefusalResponseSchema",
  "company_host_designate.request": "CompanyWorkHostDesignateRequestSchema",
  "company_host_designate.response": "CompanyWorkHostDesignateResponseSchema",
  "company_host_statement_set.request": "CompanyWorkHostStatementSetRequestSchema",
  "company_host_statement_set.response": "CompanyWorkHostStatementSetResponseSchema",
  "company_host_sync.request": "CompanyWorkHostSyncRequestSchema",
  "company_host_sync.response": "CompanyWorkHostSyncResponseSchema",
  "company_ticket_redeem.request": "CompanyWorkTicketRedeemRequestSchema",
  "company_ticket_redeem.response": "CompanyWorkTicketRedeemResponseSchema",
  "company_ticket_settle.request": "CompanyWorkTicketSettleRequestSchema",
  "company_ticket_settle.response": "CompanyWorkTicketSettleResponseSchema",
  "company_run_open.request": "CompanyWorkRunOpenRequestSchema",
  "company_run_open.response": "CompanyWorkRunOpenResponseSchema",
  "company_run_close.request": "CompanyWorkRunCloseRequestSchema",
  "company_run_close.response": "CompanyWorkRunCloseResponseSchema",
  "company_cleanup_claim.request": "CompanyWorkCleanupClaimRequestSchema",
  "company_cleanup_claim.response": "CompanyWorkCleanupClaimResponseSchema",
  "company_cleanup_receipt.request": "CompanyWorkCleanupReceiptRequestSchema",
  "company_cleanup_receipt.response": "CompanyWorkCleanupReceiptResponseSchema",
  "company_cleanup_status.request": "CompanyWorkCleanupStatusRequestSchema",
  "company_cleanup_status.response": "CompanyWorkCleanupStatusResponseSchema",
};
const ajvValidators = Object.fromEntries(
  Object.entries(messageToJsonSchema).map(([msg, schemaName]) => [msg, ajv.compile(schemas[schemaName])]),
);
for (const [name, [message, value, violation]] of Object.entries(fixtures18)) {
  const valid = ajvValidators[message](value);
  assert.equal(Boolean(valid), !violation, `Ajv 2020 mismatch for fixtures/1.8/${name}.json (${message})`);
}

const recovery = {
  unit2Installed: true, workBlockPresent: false, rollout: false, entitled: false, ownerBearer: true,
  op: "work_floor_read", request: floorReadReq, status: 200, response: floorReadRes, newAcceptanceEpoch: 8,
};
const seal = { history: [], receipt: cleanupReceiptSealRes, deviceReferencesCleared: false, b1Blocked: true, runsSettled: true, unit1RollbackBlocked: true };
const erase = { history: [2], receipt: cleanupReceiptEraseRes, deviceReferencesCleared: true, b1Blocked: false, runsSettled: true, unit1RollbackBlocked: false };
const cases = [
  ["r4-1-seal", "CompanyWorkCustodyCaseSchema", seal, true],
  ["r4-1-seal-cannot-unblock", "CompanyWorkCustodyCaseSchema", { ...seal, b1Blocked: false }, false],
  ["r4-1-erase-after-resume", "CompanyWorkCustodyCaseSchema", erase, true],
  ["r4-1-incomplete-history", "CompanyWorkCustodyCaseSchema", { ...erase, receipt: { ...erase.receipt, dischargedTransitions: [3] } }, false],
  ["r4-2-owner-floor", "CompanyWorkFloorRecoveryCaseSchema", recovery, true],
  ["r4-2-incorrectly-gated", "CompanyWorkFloorRecoveryCaseSchema", { ...recovery, status: 403, response: { error: "capability_off" } }, false],
];
for (const [id, name, data, valid] of cases) {
  assert.equal(ajv.compile(schemas[name])(data), valid, id);
}
outputs.set("amendment-cases.json", json(cases.map(([id, schema, data, valid]) => ({ id, schema, data, valid }))));
contract.pack_files = ["contract.json", ...outputs.keys()].sort((a, b) =>
  Buffer.compare(Buffer.from(a), Buffer.from(b)),
);
outputs.set("contract.json", json(contract));

const digest = createHash("sha256");
for (const name of contract.pack_files) {
  const pathBytes = Buffer.from(name, "utf8");
  const body = outputs.get(name);
  const pathLen = Buffer.alloc(4);
  const bodyLen = Buffer.alloc(8);
  pathLen.writeUInt32BE(pathBytes.length, 0);
  bodyLen.writeBigUInt64BE(BigInt(body.length), 0);
  digest.update(pathLen).update(pathBytes).update(bodyLen).update(body);
}
const pin = digest.digest("hex");
outputs.set("PINNED-SHA256", Buffer.from(`${pin}\n`, "utf8"));

const checking = process.argv.includes("--check");
for (const [name, body] of outputs) {
  if (checking) {
    assert.deepEqual(read(target, name), body, `drift in spec/work-route/v1.8/${name}`);
  } else {
    const file = new URL(name, target);
    mkdirSync(new URL("./", file), { recursive: true });
    writeFileSync(file, body);
  }
}

console.log(`OK work-route 1.8 pack ${checking ? "matches" : "written"} sha256=${pin} added_fixtures=${Object.keys(fixtures18).length} total_fixtures=${contract.fixtures.length}`);
