import { z } from "zod";
import {
  AccountConnectionsSchema, AccountPlanFactReportSchema, AccountPlanFactReportReplySchema, AccountPlanModelsSchema, WorkRelaySelectionSetSchema, WorkRelaySyncPullSchema, WorkRelaySyncPageSchema, WORK_CONSENT_DEVICES_MAX,
  WORK_PLAN_PROVIDERS, WORK_PROVISIONAL, WORK_MODEL_EFFORTS, WORK_RELAY_EFFORTS, WorkAgentEnrollmentSchema, WorkRelayAgentSubscriptionSchema, WorkRelayConsentRecordSchema, WorkRelayConsentRevokeSchema, WorkRelayConsentSetSchema,
  WorkEnrollmentFactsSchema, WorkGateIdSchema, WorkGrantCarrySchema, WorkMacEventSchema, WorkSettlementSchema, WorkSettlementsReplySchema,
  WorkPlanReadinessRequestSchema, WorkPlanReadinessSchema, WorkSettlementsReportSchema, WorkRelaySubscriptionStateSchema, WorkSyncAck12Schema,
  WorkSyncPage12Schema, WorkSyncPageSchema, WorkSyncPull12Schema,
  WORK_RELAY_OPENCODE_GO_PLAN, WORK_RELAY_PLANS_16, WorkRelayPlan16Schema,
  WorkRelayAgentSubscription16Schema, WorkRelayConsentRecord16Schema, WorkRelayConsentRevoke16Schema, WorkRelayConsentSet16Schema,
  WorkRelayPlanEligibility16Schema,
  WorkRelaySelectionSet16Schema, WorkRelaySubscriptionReport16Schema, WorkRelaySubscriptionReportReply16Schema,
  WorkRelaySubscriptionState16Schema, WorkRelaySyncPull16Schema, workRelaySyncPageConsistent,
  WorkRelaySelectionSetEffortV2Schema, WorkRelaySelectionSet16EffortV2Schema, WorkRelayStoredSelectionSchema,
  WorkRelayStoredSelectionBodySchema, WorkRelayStoredSyncPage16Schema,
  WorkRelaySubscriptionReportEffortV2Schema, WorkRelaySubscriptionStateEffortV2Schema,
  WorkAccountConsentReadSchema, WorkAccountConsentRecordSchema, WorkAccountConsentRecordWithHistorySchema, WorkAccountConsentRevokeSchema, WorkAccountConsentSetSchema,
  WorkHeartbeatRequestSchema, WorkHeartbeatReplySchema, WorkAccountSnapshotRequestSchema, WorkAccountSnapshotSchema,
  WorkPlanEligibilityWithMachinesSchema, WorkPlanEligibilityWithMachines16Schema,
  WorkPhoneHostSetRequestSchema, WorkPhoneHostSetResponseSchema,
  WorkPhoneHostClearRequestSchema, WorkPhoneHostClearResponseSchema,
  WorkPhoneDirectoryReadRequestSchema, WorkPhoneDirectoryReadResponseSchema,
  WorkPhoneProjectClassifyRequestSchema, WorkPhoneProjectClassifyResponseSchema,
  WorkPhoneProjectClassificationClearRequestSchema, WorkPhoneProjectClassificationClearResponseSchema,
  WorkPhoneProjectClassificationsReadRequestSchema, WorkPhoneProjectClassificationsReadResponseSchema,
  COMPANY_WORK_LIMITS,
  CompanyWorkCleanupClaimRequestSchema, CompanyWorkCleanupClaimResponseSchema,
  CompanyWorkCleanupReceiptRequestSchema, CompanyWorkCleanupReceiptResponseSchema,
  CompanyWorkCleanupStatusRequestSchema, CompanyWorkCleanupStatusResponseSchema,
  CompanyWorkFloorReadRequestSchema, CompanyWorkFloorReadResponseSchema,
  CompanyWorkHostDesignateRequestSchema, CompanyWorkHostDesignateResponseSchema,
  CompanyWorkHostProofEnvelopeSchema,
  CompanyWorkHostStatementSetRequestSchema, CompanyWorkHostStatementSetResponseSchema,
  CompanyWorkHostSyncRequestSchema, CompanyWorkHostSyncResponseSchema,
  CompanyWorkRunCloseRequestSchema, CompanyWorkRunCloseResponseSchema,
  CompanyWorkRunOpenRequestSchema, CompanyWorkRunOpenResponseSchema,
  CompanyWorkTicketRedeemRequestSchema, CompanyWorkTicketRedeemResponseSchema,
  CompanyWorkTicketSettleRequestSchema, CompanyWorkTicketSettleResponseSchema,
  WorkRelayPriorityReadRequestSchema, WorkRelayPrioritySchema, WorkRelayPrioritySetRequestSchema,
  type CompanyWorkHostProofOp,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { CompanyWorkOperationError, isCompanyWorkRefusalCode } from "./company-work-errors.ts";
import { companyBaseMacEnabled, companyWorkRolloutEnabled, companyWorkTargetAudience, isCompanyWorkCallerEntitled } from "./company-work-config.ts";
import { openProviderKey, sealProviderKey, validT3McpCredential, type ProviderCustody } from "./provider-connection-custody.ts";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { deviceIdentityRow, provenDeviceIdentity, signedBodyMatches, type DeviceIdentity } from "./device-identity-proof.ts";
import { workDesktopPeerOperation, type MobilePeerSessionCheck } from "./work-desktop-peer.ts";
import { isAllowedWorkPhoneEndpoint, verifyWorkPhoneEnvironmentSignature, verifyWorkPhoneP256Signature } from "./work-phone.ts";

// Self-work slice A, lane P: the Shell half of the Work route's platform surface (contract spec/work-route/v1,
// atum.work-route/1). Everything here rides the OWNER's signed-in session (the Mac's main process, the same
// bearer that already brings the agent list): enrollment facts, the Mac-minted grant carry, the revocation and
// agent-change sync, the Mac's own events and the owner's per-Mac agent switch. The agent's side is
// host-work.ts. Nothing here talks to Cloudflare, and no response ever contains a grant.
//
// Decision D20 (owner, 2026-11-21): one Atum service token at the edge; the Mac's grant tells assistants apart.
// So the platform never maps a token to an agent, and the shared token's secret is never read here: it reaches a
// cloud computer through the existing host credential custody (docs/operations/work-route.md).

export const WORK_OPERATIONS = [
  "work_enroll", "work_sync_pull", "work_sync_ack", "work_mac_event", "work_mac_settlements", "work_grant_carry", "work_agent_remove", "work_agent_add",
  // atum.work-route/1.2 (self-work slice B): the plan fact the Mac reports, and the owner's opt-in consent (set, revoke, read).
  "account_connections_read", "work_subscription_report", "work_consent_set", "work_consent_revoke", "work_subscription_read",
  // REQ-WORK-CONSENT-UX-01: account-level once-and-done Work consent operations.
  "work_account_consent_read", "work_account_consent_set", "work_account_consent_revoke",
  "work_selection_read", "work_selection_set", "work_plan_eligibility_read", "work_plan_readiness_read",
  "work_t3_mcp_set", "work_t3_mcp_clear",
  // atum.work-route/1.5 (Mac choice): the Mac's own keep-awake fact, stored beside its presence and used by the Automatic ranking.
  "work_power_report",
  // REQ-SUBSCRIPTION-RELAY-10X-01 Slice 1: real-time 30 s Mac heartbeat and single-RPC account snapshot.
  "work_heartbeat", "work_account_snapshot",
  "work_desktop_peer_host_set", "work_desktop_peer_host_clear", "work_desktop_peers_read", "work_desktop_peer_assertion_mint",
  // atum.work-desktop-peer/1.1: the online check a target Mac makes before it serves a peer. The contract's signed writes reuse the operations above.
  "work_desktop_peer_check",
  // atum.work-route/1.9: the owner's saved Mac order.
  "work_relay_priority_read", "work_relay_priority_set",
  // RD-7 Mobile Work v1 (atum.work-route/1.7): signed host statement, phone directory, and project classification authority.
  "work_phone_host_set", "work_phone_host_clear", "work_phone_directory_read",
  "work_project_classify", "work_project_classification_clear", "work_project_classifications_read",
  // REQ-SPACE-WORK-SPLIT-01 Phase 2 (atum.work-route/1.8): Personal floor read + 10 Company Work host & cleanup operations.
  "work_floor_read",
  "company_work_host_designate", "company_work_host_statement_set", "company_work_host_sync",
  "company_work_ticket_redeem", "company_work_ticket_settle",
  "company_work_run_open", "company_work_run_close",
  "company_work_cleanup_claim", "company_work_cleanup_receipt", "company_work_cleanup_status",
] as const;
export type WorkOperation = (typeof WORK_OPERATIONS)[number];
export function isWorkOperation(value: unknown): value is WorkOperation {
  return typeof value === "string" && (WORK_OPERATIONS as readonly string[]).includes(value);
}

/**
 * The largest valid work.mac.settlements body: 64 reports of the widest fields measure 19,699 bytes (a typical full batch about 14.4 KB),
 * so the device-services route reads up to this bound for that one operation and holds every other operation to 8 KiB.
 */
export const WORK_SETTLEMENTS_BODY_MAX_BYTES = 24576;
/**
 * The largest valid work.consent.set: 256 assistants and 32 Macs of 36-character ids measure about 11.4 KB, so that one operation may
 * read up to this bound (atum.work-route/1.2). Every other Work operation stays at 8 KiB.
 */
export const WORK_CONSENT_BODY_MAX_BYTES = 16384;
/** The body bound above the 8 KiB default, including JSON overhead for an 8192-byte MCP credential. */
export function workBodyLimit(operation: unknown): number {
  if (operation === "work_mac_settlements" || operation === "work_t3_mcp_set") return WORK_SETTLEMENTS_BODY_MAX_BYTES;
  if (
    operation === "work_consent_set"
    || operation === "work_phone_host_set"
    || operation === "company_work_host_statement_set"
    || operation === "company_work_host_designate"
  ) return WORK_CONSENT_BODY_MAX_BYTES;
  return 0;
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const uuid = z.string().regex(UUID);
const safe = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const agentReadRequest = z.object({ agentPrincipal: uuid }).strict();
const selectionSnapshot = z.object({ revision: safe, selection: WorkRelayStoredSelectionBodySchema.nullable() }).strict();
// SQL may contain a 1.6 choice for an entitled agent even when the Mac still reads the 1.3 catalogue.
const legacySyncProjection = z.strictObject({
  ...WorkRelaySyncPageSchema.shape,
  selections: WorkRelayStoredSyncPage16Schema.shape.selections,
}).refine(workRelaySyncPageConsistent);
const planEligibilityRow = z.object({
  plan: z.enum(WORK_PLAN_PROVIDERS),
  status: z.enum(["selectable", "connect", "unavailable"]),
  models: z.array(AccountPlanModelsSchema.element),
}).strict().refine(({ status, models }) => (status === "selectable") === (models.length > 0)
  && new Set(models.map(model => model.id)).size === models.length);
const planEligibility = z.object({
  plans: z.array(planEligibilityRow).length(WORK_PLAN_PROVIDERS.length)
    .refine(plans => new Set(plans.map(row => row.plan)).size === plans.length),
}).strict();

export const WORK_SELECTION_EFFORT_HEADER = "x-atum-work-selection-effort";

function withoutSelectionEffort<T extends { plan: string; effort?: string | undefined }>(selection: T): Omit<T, "effort"> {
  const { effort: _effort, ...legacy } = selection;
  return legacy;
}

/**
 * atum.work-route/1.5 (Mac choice): the request header that says "this client reads and writes `deviceServiceId` on the Work
 * selection and `machines` on the plan eligibility read". Older desktop and phone builds parse those replies strictly, so a
 * request without the header never receives the field and may not send it (the twin of WORK_SELECTION_EFFORT_HEADER).
 */
export const WORK_SELECTION_DEVICE_HEADER = "x-atum-work-selection-device";

function withoutSelectionDevice<T extends { deviceServiceId?: string | undefined }>(selection: T): Omit<T, "deviceServiceId"> {
  const { deviceServiceId: _device, ...legacy } = selection;
  return legacy;
}

const t3McpUrl = z.string().refine(value => {
  if (!/^https:\/\/[^/@?#\s\\]+(?:\/[^?#\s\\]*)?\/mcp$/u.test(value)) return false;
  try { return new URL(value).pathname.endsWith("/mcp"); } catch { return false; }
});
const t3McpDevice = z.object({ deviceServiceId: uuid }).strict();
const powerReport = z.object({ deviceServiceId: uuid, keepAwake: z.boolean() }).strict();
const t3McpExpiry = t3McpDevice.extend({ expiresAt: safe.positive() });
const t3McpSet = t3McpExpiry.extend({ connectUrl: t3McpUrl, credential: z.string().refine(validT3McpCredential) });

function t3McpAad(owner: string, device: string, url: string, expiresAt: number): string {
  return JSON.stringify([owner, device, url, expiresAt]);
}

const enrollRequest = z.object({
  deviceServiceId: uuid,
  socketPath: WorkEnrollmentFactsSchema.shape.socketPath,
  gateId: WorkGateIdSchema,
  workGrant: WorkEnrollmentFactsSchema.shape.workGrant,
}).strict();
const enrollResponse = z.object({ deviceServiceId: uuid, work: WorkEnrollmentFactsSchema.nullable() }).strict();
const ackResponse = z.object({ deviceServiceId: uuid, appliedSeq: safe, settledSeq: safe, headSeq: safe }).strict();
const eventResponse = z.object({ deviceServiceId: uuid, routeEpoch: z.number().int().min(1), routeState: z.enum(["open", "closed"]) }).strict();
const carryResponse = z.object({ deviceServiceId: uuid, agentPrincipal: uuid, agentGeneration: z.number().int().min(1), expiresAt: safe }).strict();
const agentSetRequest = z.object({ deviceServiceId: uuid, agentPrincipal: uuid }).strict();
const agentSetResponse = z.object({ deviceServiceId: uuid, agentPrincipal: uuid, excluded: z.boolean(), headSeq: safe }).strict();

function parsed<S extends z.ZodTypeAny>(schema: S, value: unknown): z.infer<S> {
  const result = schema.safeParse(value);
  if (!result.success) throw new CloudAuthorityError(400, "invalid");
  return result.data;
}
function answered<S extends z.ZodTypeAny>(schema: S, value: unknown, deviceServiceId: string): z.infer<S> {
  // A reply the contract does not describe, or one about another Mac, is the platform's fault: 503, never a guess.
  const result = schema.safeParse(value);
  if (!result.success || (result.data as { deviceServiceId?: string }).deviceServiceId !== deviceServiceId) throw new CloudAuthorityError(503);
  return result.data;
}

function readConsentRecord(value: unknown, provider: string, supportsOpenCodeGo: boolean) {
  const record = (supportsOpenCodeGo ? WorkRelayConsentRecord16Schema : WorkRelayConsentRecordSchema).safeParse(value);
  if (!record.success || record.data.provider !== provider) throw new CloudAuthorityError(503);
  return record.data;
}

// The withdrawal is already committed. Stop the runs SQL selected for this exact
// revision; a failed delivery never changes the owner's reply. Off by default: no call.
async function stopWithdrawnWork(rpc: Rpc, owner: string, plan: string | null, record: { state: string; revision: number }): Promise<void> {
  if (record.state !== "off" || !companyBaseMacEnabled()) return;
  await import("./scoped-work-relay.ts").then(relay => relay.stopWithdrawnScopedWork(rpc, "scoped_work_withdrawn_targets",
    { p_owner: owner, p_plan: plan, p_revision: record.revision }), () => undefined);
}

/** The sealing context binds a grant to its account, Mac and agent: a copy lifted onto another row never opens. */
export const workGrantAad = (owner: string, device: string, agent: string) => `${owner}:${device}:${agent}`;

/**
 * One Work operation of the owner's Mac. `input` is the request body already read as JSON; its `operation` names
 * the call. Returns the reply body. The owner is the signed-in principal, never a body field: every message that
 * carries an account id must name exactly this owner (the SQL checks it again).
 */
export interface WorkPhoneOperationOptions {
  nowMs?: () => number;
  allowedEndpointSuffixes?: readonly string[];
  companyWorkEnabled?: () => boolean;
  companyWorkTargetAudience?: () => "internal" | "public";
  /** Reads whether the phone session behind a mobile peer binding still stands. Absent: mobile checks are unavailable. */
  mobilePeerSession?: MobilePeerSessionCheck;
}

function unwrapCompanyWorkOpResult(raw: unknown): Record<string, unknown> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new CompanyWorkOperationError("unavailable");
  }
  const rec = raw as Record<string, unknown>;
  if (typeof rec.ok !== "boolean") {
    throw new CompanyWorkOperationError("unavailable");
  }
  if (!rec.ok) {
    throw new CompanyWorkOperationError(
      isCompanyWorkRefusalCode(rec.error) ? rec.error : "unavailable",
    );
  }
  const { ok: _ok, ...rest } = rec;
  return rest;
}

async function requireCompanyWorkRolloutAndEntitlement(
  rpc: Rpc,
  owner: string,
  options: WorkPhoneOperationOptions,
): Promise<void> {
  const enabled = options.companyWorkEnabled
    ? options.companyWorkEnabled()
    : companyWorkRolloutEnabled(process.env);
  if (!enabled) {
    throw new CompanyWorkOperationError("capability_off");
  }
  const audience = options.companyWorkTargetAudience
    ? options.companyWorkTargetAudience()
    : companyWorkTargetAudience(process.env);
  const entitled = await isCompanyWorkCallerEntitled(rpc, owner, audience);
  if (!entitled) {
    throw new CompanyWorkOperationError("capability_off");
  }
}

async function verifyCompanyWorkHostProof(
  rpc: Rpc,
  owner: string,
  expectedOp: CompanyWorkHostProofOp,
  rest: Record<string, unknown>,
  nowSec: number,
): Promise<{
  device: DeviceIdentity;
  proof: z.infer<typeof CompanyWorkHostProofEnvelopeSchema>["proof"];
}> {
  const envelopeParsed = CompanyWorkHostProofEnvelopeSchema.safeParse(rest.hostProof);
  if (!envelopeParsed.success || envelopeParsed.data.proof.op !== expectedOp) {
    throw new CompanyWorkOperationError("bad_host_proof");
  }
  const { proof, signature } = envelopeParsed.data;
  const { hostProof: _proof, ...bodyWithoutProof } = rest;
  if (!signedBodyMatches(bodyWithoutProof, proof.bodySha256)
    || Math.abs(nowSec - proof.iat) > COMPANY_WORK_LIMITS.hostProofIatWindowSeconds) {
    throw new CompanyWorkOperationError("bad_host_proof");
  }
  const { verifyCompanyWorkHostProofSignature } = await import("./company-work.ts");
  const device = await provenDeviceIdentity(rpc, owner, proof,
    identityKey => verifyCompanyWorkHostProofSignature(identityKey, proof, signature));
  if (!device) throw new CompanyWorkOperationError("bad_host_proof");
  return { device, proof };
}

async function requireEntitledCompanyWorkHostProof(
  rpc: Rpc,
  owner: string,
  expectedOp: CompanyWorkHostProofOp,
  rest: Record<string, unknown>,
  nowSec: number,
  options: WorkPhoneOperationOptions,
) {
  const enabled = options.companyWorkEnabled
    ? options.companyWorkEnabled()
    : companyWorkRolloutEnabled(process.env);
  if (!enabled) {
    throw new CompanyWorkOperationError("capability_off");
  }
  const [entitlementOutcome, proofOutcome] = await Promise.allSettled([
    requireCompanyWorkRolloutAndEntitlement(rpc, owner, options),
    verifyCompanyWorkHostProof(rpc, owner, expectedOp, rest, nowSec),
  ]);
  if (entitlementOutcome.status === "rejected") {
    throw entitlementOutcome.reason;
  }
  if (proofOutcome.status === "rejected") {
    throw proofOutcome.reason;
  }
  return proofOutcome.value;
}

function parseCompanyWorkInput<S extends z.ZodTypeAny>(schema: S, value: unknown): z.infer<S> {
  const result = schema.safeParse(value);
  if (!result.success) throw new CompanyWorkOperationError("bad_signature");
  return result.data;
}

function parseCompanyWorkOutput<S extends z.ZodTypeAny>(schema: S, value: unknown): z.infer<S> {
  const result = schema.safeParse(value);
  if (!result.success) throw new CompanyWorkOperationError("unavailable");
  return result.data;
}

export async function workOperation(rpc: Rpc, owner: string, input: Record<string, unknown>, custody: ProviderCustody | null, supportsSelectionEffort = false, supportsSelectionDevice = false, supportsOpenCodeGo = false, supportsModelEffort = false, workPhoneOptions: WorkPhoneOperationOptions = {}): Promise<unknown> {
  const { operation, ...rest } = input;
  const readEffort = <T extends { plan: string; effort?: string | undefined }>(selection: T) =>
    supportsModelEffort || (supportsSelectionEffort && WORK_RELAY_EFFORTS.some(level => level === selection.effort))
      ? selection : withoutSelectionEffort(selection);
  if (!isWorkOperation(operation)) throw new CloudAuthorityError(400, "invalid");
  switch (operation) {
    case "work_desktop_peer_host_set":
    case "work_desktop_peer_host_clear":
    case "work_desktop_peers_read":
    case "work_desktop_peer_assertion_mint":
    case "work_desktop_peer_check":
      return workDesktopPeerOperation(rpc, owner, input, workPhoneOptions.nowMs, workPhoneOptions.mobilePeerSession);
    case "work_relay_priority_read": {
      parsed(WorkRelayPriorityReadRequestSchema, input);
      const saved = WorkRelayPrioritySchema.safeParse(await rpc("work_relay_priority_read", { p_owner: owner }));
      // An unreadable order is an outage. Answering "no order" would silently turn the owner's choice into Automatic.
      if (!saved.success) throw new CloudAuthorityError(503, "unavailable");
      return saved.data;
    }
    case "work_relay_priority_set": {
      const { expectedRevision, deviceOrder } = parsed(WorkRelayPrioritySetRequestSchema, input);
      const saved = WorkRelayPrioritySchema.safeParse(await rpc("work_relay_priority_set", {
        p_owner: owner, p_input: { expectedRevision, deviceOrder },
      }));
      // SQL may keep the revision for an unchanged order. Any other answer is not the write that was asked for.
      if (!saved.success || (saved.data.revision !== expectedRevision && saved.data.revision !== expectedRevision + 1)
        || JSON.stringify(saved.data.deviceOrder) !== JSON.stringify(deviceOrder)) throw new CloudAuthorityError(503, "unavailable");
      return saved.data;
    }
    case "work_enroll": {
      const body = parsed(enrollRequest, rest);
      const result = await rpc("device_service_work_enroll", { p_owner: owner, p_input: { operation, ...body } });
      return answered(enrollResponse, result, body.deviceServiceId);
    }
    case "work_selection_set": {
      const writeSchema = (supportsModelEffort
        ? supportsOpenCodeGo ? WorkRelaySelectionSet16EffortV2Schema : WorkRelaySelectionSetEffortV2Schema
        : supportsOpenCodeGo ? WorkRelaySelectionSet16Schema : WorkRelaySelectionSetSchema
      ).extend({ requireConsent: z.literal(true).optional() }).strict();
      const body = parsed(writeSchema, rest);
      const requestedEffort = "effort" in body.selection ? body.selection.effort : undefined;
      // A client that did not say it knows the Mac choice never names one. Absent keeps the stored choice, so an older client can never clear it.
      if (!supportsSelectionDevice && Object.hasOwn(body.selection, "deviceServiceId")) throw new CloudAuthorityError(400, "invalid");
      const result = WorkRelayStoredSelectionSchema.safeParse(
        await rpc("device_service_work_selection_set", {p_owner: owner, p_input: {operation, ...body}}));
      if (!result.success || result.data.plan !== body.selection.plan || result.data.model !== body.selection.model) throw new CloudAuthorityError(503);
      const storedEffort = "effort" in result.data ? result.data.effort : undefined;
      if (storedEffort !== requestedEffort ||
          (Object.hasOwn(body.selection, "deviceServiceId") && result.data.deviceServiceId !== (body.selection.deviceServiceId ?? undefined))) {
        throw new CloudAuthorityError(503);
      }
      const selection = supportsSelectionDevice ? result.data : withoutSelectionDevice(result.data);
      return supportsModelEffort || !storedEffort || WORK_RELAY_EFFORTS.some(level => level === storedEffort)
        ? selection : withoutSelectionEffort(selection);
    }
    case "work_selection_read": {
      const { agentPrincipal } = parsed(agentReadRequest, rest);
      const result = selectionSnapshot.safeParse(await rpc("device_service_work_selection_read", {
        p_owner: owner, p_agent: agentPrincipal,
      }));
      if (!result.success) throw new CloudAuthorityError(503);
      const { revision, selection: stored } = result.data;
      // Earlier desktops validate this snapshot with a strict schema: each optional field is dropped for a client that did not ask for it.
      const visible = !supportsOpenCodeGo && stored?.plan === WORK_RELAY_OPENCODE_GO_PLAN ? null : stored;
      const selection = visible && (supportsSelectionDevice ? visible : withoutSelectionDevice(visible));
      const efforts = supportsModelEffort ? WORK_MODEL_EFFORTS : supportsSelectionEffort ? WORK_RELAY_EFFORTS : undefined;
      return { revision, selection: selection && readEffort(selection), ...(efforts ? { efforts } : {}) };
    }
    case "work_plan_eligibility_read": {
      const { agentPrincipal } = parsed(agentReadRequest, rest);
      const args = { p_owner: owner, p_agent: agentPrincipal, p_plans: supportsOpenCodeGo ? WORK_RELAY_PLANS_16 : WORK_PLAN_PROVIDERS };
      if (!supportsSelectionDevice) {
        const result = (supportsOpenCodeGo ? WorkRelayPlanEligibility16Schema : planEligibility)
          .safeParse(await rpc("device_service_work_plan_eligibility_read", args));
        if (!result.success) throw new CloudAuthorityError(503);
        return result.data;
      }
      // Single merged RPC: returns eligibility + live-ranked `machines` in one round-trip while preserving the exact client shape.
      const merged = (supportsOpenCodeGo ? WorkPlanEligibilityWithMachines16Schema : WorkPlanEligibilityWithMachinesSchema)
        .safeParse(await rpc("device_service_work_plan_eligibility_with_machines_read", args));
      if (!merged.success) throw new CloudAuthorityError(503);
      return merged.data;
    }
    case "work_sync_pull": {
      if (rest.contract === "1.3" || rest.contract === "1.6") {
        const body = parsed(supportsOpenCodeGo ? WorkRelaySyncPull16Schema : WorkRelaySyncPullSchema, rest);
        if (body.accountId !== owner) throw new CloudAuthorityError(400, "invalid");
        const page = answered(supportsOpenCodeGo ? WorkRelayStoredSyncPage16Schema : legacySyncProjection,
          await rpc("device_service_work_sync_pull_13", {
            p_owner: owner, p_input: { operation, ...body, contract: supportsOpenCodeGo ? "1.6" : "1.3" },
          }), body.deviceServiceId);
        if (page.accountId !== owner || (supportsOpenCodeGo && body.planConsent && !page.planConsents)) throw new CloudAuthorityError(503);
        const visible = supportsOpenCodeGo ? page.selections
          : page.selections.filter(row => row.selection.plan !== WORK_RELAY_OPENCODE_GO_PLAN);
        // A Mac that did not negotiate the Mac choice never sees `deviceServiceId`: the agent picks the server, the gate does not need it.
        const selections = supportsSelectionDevice ? visible : visible.map(({ agentPrincipal, selection }) => ({
          agentPrincipal, selection: withoutSelectionDevice(selection),
        }));
        return { ...page, selections: selections.map(({ agentPrincipal, selection }) => ({
          agentPrincipal, selection: readEffort(selection),
        })) };
      }
      // atum.work-route/1.2: a pull that says contract "1.2" is answered with the usual page plus this Mac's consent snapshot (revocation
      // rides the existing sync). A pull that does not is answered exactly as before, and a consent key in that answer is the platform's fault.
      const body = parsed(WorkSyncPull12Schema, rest);
      if (body.accountId !== owner) throw new CloudAuthorityError(400, "invalid");
      if (body.contract === "1.2") {
        const page = await rpc("device_service_work_sync_pull_12", { p_owner: owner, p_input: { operation, ...body } });
        const read = answered(WorkSyncPage12Schema, page, body.deviceServiceId);
        if (read.consent === undefined) throw new CloudAuthorityError(503);
        return read;
      }
      const page = await rpc("device_service_work_sync_pull", { p_owner: owner, p_input: { operation, ...body } });
      return answered(WorkSyncPageSchema, page, body.deviceServiceId);
    }
    case "work_sync_ack": {
      const body = parsed(WorkSyncAck12Schema, rest);
      if (body.accountId !== owner) throw new CloudAuthorityError(400, "invalid");
      // The consent revision is the 1.2 Mac's report of what it applied; without it the call is the 0524 ack, untouched.
      const name = body.consentRevision === undefined ? "device_service_work_sync_ack" : "device_service_work_sync_ack_12";
      return answered(ackResponse, await rpc(name, { p_owner: owner, p_input: { operation, ...body } }), body.deviceServiceId);
    }
    case "work_mac_event": {
      const body = parsed(WorkMacEventSchema, rest);
      if (body.accountId !== owner) throw new CloudAuthorityError(400, "invalid");
      return answered(eventResponse, await rpc("device_service_work_mac_event", { p_owner: owner, p_input: { operation, ...body } }), body.deviceServiceId);
    }
    case "work_mac_settlements": {
      // atum.work-route/1.1 work.mac.settlements: the Mac's content-free, request-correlated stop reports. The owner is the
      // signed-in principal; SQL stores each idempotently for an agent it named to this Mac and counts the rest as ignored.
      const body = parsed(WorkSettlementsReportSchema, rest);
      if (body.accountId !== owner) throw new CloudAuthorityError(400, "invalid");
      const result = await rpc("device_service_work_mac_settlements", { p_owner: owner, p_input: { operation, ...body } });
      const reply = answered(WorkSettlementsReplySchema, result, body.deviceServiceId);
      // The Mac clears its queue on any 2xx, so the reply must account for EVERY report it sent: accepted + ignored is exactly the number
      // submitted. A reply that counts more, or fewer, is the platform's fault and is never a 2xx.
      if (reply.accepted + reply.ignored !== body.reports.length) throw new CloudAuthorityError(503);
      return reply;
    }
    case "work_grant_carry": {
      const body = parsed(WorkGrantCarrySchema, rest);
      if (body.gateId.accountId !== owner) throw new CloudAuthorityError(400, "invalid");
      // A missing or malformed custody key is a closed 503, never a plaintext fallback.
      if (!custody) throw new CloudAuthorityError(503, "unavailable");
      const device = body.gateId.deviceServiceId;
      const { grant, ...facts } = body;
      const sealed = sealProviderKey(grant, custody, "work_grant", workGrantAad(owner, device, body.agentPrincipal));
      const result = await rpc("device_service_work_grant_carry", {
        p_owner: owner, p_input: { operation, deviceServiceId: device, ...facts }, p_sealed: sealed, p_key_version: custody.keyVersion,
      });
      return answered(carryResponse, result, device);
    }
    case "work_t3_mcp_set": {
      const { deviceServiceId, connectUrl, credential, expiresAt } = parsed(t3McpSet, rest);
      if (expiresAt <= Date.now()) throw new CloudAuthorityError(400, "invalid");
      if (!custody) throw new CloudAuthorityError(503, "unavailable");
      const sealed = sealProviderKey(credential, custody, "work_t3_mcp", t3McpAad(owner, deviceServiceId, connectUrl, expiresAt));
      const result = await rpc("device_service_work_t3_mcp_set", {
        p_owner: owner, p_device_service: deviceServiceId, p_connect_url: connectUrl,
        p_sealed: sealed, p_key_version: custody.keyVersion, p_expires_at_ms: expiresAt,
      });
      const receipt = answered(t3McpExpiry, result, deviceServiceId);
      if (receipt.expiresAt !== expiresAt) throw new CloudAuthorityError(503);
      return receipt;
    }
    case "work_power_report": {
      // The Mac's own keep-awake setting. SQL stores it for that Mac of this owner only; it carries no secret and no content.
      const { deviceServiceId, keepAwake } = parsed(powerReport, rest);
      return answered(t3McpDevice, await rpc("device_service_power_report", {
        p_owner: owner, p_device_service: deviceServiceId, p_keep_awake: keepAwake,
      }), deviceServiceId);
    }
    case "work_heartbeat": {
      // Real-time 30 s Mac liveness heartbeat; bound to owner and active Work route enrollment, with server-owned timestamps.
      const body = parsed(WorkHeartbeatRequestSchema, rest);
      if (body.accountId !== owner) throw new CloudAuthorityError(400, "invalid");
      const reply = answered(WorkHeartbeatReplySchema, await rpc("device_service_work_heartbeat", {
        p_owner: owner, p_input: { operation, ...body },
      }), body.deviceServiceId);
      if (reply.routeEpoch !== body.routeEpoch) throw new CloudAuthorityError(503);
      return reply;
    }
    case "work_account_snapshot": {
      // Single-RPC account-level snapshot combining 0605 consent, all 4 plans + liveness, connections, and cloud subscriptions.
      parsed(WorkAccountSnapshotRequestSchema, rest);
      const snapshot = WorkAccountSnapshotSchema.safeParse(
        await rpc("device_service_work_account_snapshot", { p_owner: owner }),
      );
      if (!snapshot.success) throw new CloudAuthorityError(503);
      return snapshot.data;
    }
    case "work_t3_mcp_clear": {
      const { deviceServiceId } = parsed(t3McpDevice, rest);
      return answered(t3McpDevice, await rpc("device_service_work_t3_mcp_clear", {
        p_owner: owner, p_device_service: deviceServiceId,
      }), deviceServiceId);
    }
    case "work_subscription_report": {
      // Validate and forward only the device capability projection.
      // Published report shapes remain strict. V2 reporters opt in by supplying the native model
      // metadata. OpenCode Go retains the unchanged 1.6 report, which never carried effort.
      const reportSchema = z.union([
        supportsOpenCodeGo ? WorkRelaySubscriptionReport16Schema : AccountPlanFactReportSchema,
        WorkRelaySubscriptionReportEffortV2Schema,
      ]);
      const body = parsed(reportSchema, rest);
      if (body.accountId !== owner) throw new CloudAuthorityError(400, "invalid");
      const reply = answered(supportsOpenCodeGo ? WorkRelaySubscriptionReportReply16Schema : AccountPlanFactReportReplySchema,
        await rpc("device_service_work_subscription_report", { p_owner: owner, p_input: { operation, ...body } }), body.deviceServiceId);
      if (reply.provider !== body.provider) throw new CloudAuthorityError(503);
      return reply;
    }
    case "work_plan_readiness_read": {
      parsed(WorkPlanReadinessRequestSchema, input);
      const snapshot = WorkPlanReadinessSchema.safeParse(await rpc("device_service_work_plan_readiness_read", { p_owner: owner }));
      if (!snapshot.success) throw new CloudAuthorityError(503);
      return snapshot.data;
    }
    case "account_connections_read": {
      parsed(z.object({}).strict(), rest);
      const registry = AccountConnectionsSchema.safeParse(await rpc("account_connections", { p_owner: owner }));
      if (!registry.success) throw new CloudAuthorityError(503);
      return registry.data;
    }
    case "work_consent_set": {
      // The account is the signed-in owner's, never a field; the SQL checks that every named assistant and Mac is the owner's own.
      const body = parsed(supportsOpenCodeGo ? WorkRelayConsentSet16Schema : WorkRelayConsentSetSchema, rest);
      const record = await rpc("device_service_work_consent_set", { p_owner: owner, p_input: { operation, ...body } });
      return readConsentRecord(record, body.provider, supportsOpenCodeGo);
    }
    case "work_consent_revoke": {
      const body = parsed(supportsOpenCodeGo ? WorkRelayConsentRevoke16Schema : WorkRelayConsentRevokeSchema, rest);
      const record = readConsentRecord(await rpc("device_service_work_consent_revoke", { p_owner: owner, p_input: { operation, ...body } }), body.provider, supportsOpenCodeGo);
      await stopWithdrawnWork(rpc, owner, body.provider, record);
      return record;
    }
    case "work_account_consent_read": {
      const body = parsed(WorkAccountConsentReadSchema, rest);
      const schema = body.includeHistory === true
        ? WorkAccountConsentRecordWithHistorySchema
        : WorkAccountConsentRecordSchema;
      const record = schema.safeParse(
        await rpc("device_service_work_account_consent_read", { p_owner: owner, p_input: { operation, ...body } }),
      );
      if (!record.success) throw new CloudAuthorityError(503);
      return record.data;
    }
    case "work_account_consent_set": {
      const body = parsed(WorkAccountConsentSetSchema, rest);
      const record = WorkAccountConsentRecordSchema.safeParse(
        await rpc("device_service_work_account_consent_set", { p_owner: owner, p_input: { operation, ...body } }),
      );
      if (!record.success) throw new CloudAuthorityError(503);
      return record.data;
    }
    case "work_account_consent_revoke": {
      parsed(WorkAccountConsentRevokeSchema, rest);
      const record = WorkAccountConsentRecordSchema.safeParse(
        await rpc("device_service_work_account_consent_revoke", { p_owner: owner, p_input: { operation } }),
      );
      if (!record.success) throw new CloudAuthorityError(503);
      await stopWithdrawnWork(rpc, owner, null, record.data);
      return record.data;
    }
    case "work_subscription_read": {
      const providerSchema: z.ZodType<z.infer<typeof WorkRelayPlan16Schema>> =
        supportsOpenCodeGo ? WorkRelayPlan16Schema : z.enum(WORK_PLAN_PROVIDERS);
      const body = parsed(z.object({ provider: providerSchema.optional(), modelEfforts: z.literal(true).optional() }).strict(), rest);
      const provider = body.provider ?? "codex";
      const stateSchema = body.modelEfforts && provider !== WORK_RELAY_OPENCODE_GO_PLAN
        ? WorkRelaySubscriptionStateEffortV2Schema
        : supportsOpenCodeGo ? WorkRelaySubscriptionState16Schema : WorkRelaySubscriptionStateSchema;
      const state = stateSchema.safeParse(await rpc("device_service_work_subscription_state", {
        p_owner: owner, p_input: { operation, ...body },
      }));
      if (!state.success || state.data.consent.provider !== provider || state.data.facts.some(fact => fact.provider !== provider)) {
        throw new CloudAuthorityError(503);
      }
      return state.data;
    }
    case "work_agent_remove":
    case "work_agent_add": {
      const body = parsed(agentSetRequest, rest);
      return answered(agentSetResponse, await rpc("device_service_work_agent_set", { p_owner: owner, p_input: { operation, ...body } }), body.deviceServiceId);
    }
    case "work_phone_host_set": {
      const body = parsed(WorkPhoneHostSetRequestSchema, rest);
      const { statement, signature, environmentSig } = body;
      if (statement.owner !== owner) throw new CloudAuthorityError(400, "invalid");
      if (!isAllowedWorkPhoneEndpoint(statement.endpoint, process.env, workPhoneOptions.allowedEndpointSuffixes)) {
        throw new CloudAuthorityError(400, "invalid");
      }
      const nowMs = workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now();
      if (statement.expiresAt <= nowMs) throw new CloudAuthorityError(400, "invalid");

      const deviceRaw = await rpc("work_phone_device_identity", {
        p_owner: owner,
        p_device_service: statement.deviceServiceId,
      });
      if (deviceRaw === null) throw new MatrixAuthorityError(404);
      const device = deviceIdentityRow.safeParse(deviceRaw);
      if (!device.success || device.data.deviceServiceId !== statement.deviceServiceId) {
        throw new CloudAuthorityError(503);
      }
      if (device.data.state !== "active") throw new CloudAuthorityError(403, "host_revoked");
      if (device.data.enrollmentEpoch !== statement.enrollmentEpoch) {
        throw new CloudAuthorityError(409, "stale_epoch");
      }
      if (!verifyWorkPhoneP256Signature(device.data.identityKey, "HostStatement", statement, signature)) {
        throw new CloudAuthorityError(400, "bad_signature");
      }
      if (!verifyWorkPhoneEnvironmentSignature(statement.environmentKeyPem, statement, environmentSig)) {
        throw new CloudAuthorityError(400, "bad_signature");
      }

      const result = await rpc("work_phone_host_set", {
        p_owner: owner,
        p_device_service: statement.deviceServiceId,
        p_statement: statement,
        p_signature: signature,
        p_environment_signature: environmentSig,
        p_verified_identity_key_id: device.data.identityKeyId,
      });
      return answered(WorkPhoneHostSetResponseSchema, result, statement.deviceServiceId);
    }
    case "work_phone_host_clear": {
      const body = parsed(WorkPhoneHostClearRequestSchema, rest);
      const result = await rpc("work_phone_host_clear", {
        p_owner: owner,
        p_device_service: body.deviceServiceId,
      });
      return answered(WorkPhoneHostClearResponseSchema, result, body.deviceServiceId);
    }
    case "work_phone_directory_read": {
      parsed(WorkPhoneDirectoryReadRequestSchema, rest);
      const directory = WorkPhoneDirectoryReadResponseSchema.safeParse(
        await rpc("work_phone_directory", { p_owner: owner }),
      );
      if (!directory.success) throw new CloudAuthorityError(503);
      return directory.data;
    }
    case "work_project_classify": {
      const body = parsed(WorkPhoneProjectClassifyRequestSchema, rest);
      const { attestation, signature } = body;
      if (attestation.owner !== owner) throw new CloudAuthorityError(400, "invalid");

      const deviceRaw = await rpc("work_phone_device_identity", {
        p_owner: owner,
        p_device_service: attestation.deviceServiceId,
      });
      if (deviceRaw === null) throw new MatrixAuthorityError(404);
      const device = deviceIdentityRow.safeParse(deviceRaw);
      if (!device.success || device.data.deviceServiceId !== attestation.deviceServiceId) {
        throw new CloudAuthorityError(503);
      }
      if (device.data.state !== "active") throw new CloudAuthorityError(403, "host_revoked");
      if (device.data.enrollmentEpoch !== attestation.enrollmentEpoch) {
        throw new CloudAuthorityError(409, "stale_epoch");
      }
      if (!verifyWorkPhoneP256Signature(device.data.identityKey, "ProjectAttestation", attestation, signature)) {
        throw new CloudAuthorityError(400, "bad_signature");
      }

      const raw = await rpc("work_project_classify", {
        p_owner: owner,
        p_attestation: attestation,
        p_verified_identity_key_id: device.data.identityKeyId,
      });
      const classified = WorkPhoneProjectClassifyResponseSchema.safeParse(raw);
      if (
        !classified.success
        || classified.data.record.deviceServiceId !== attestation.deviceServiceId
        || classified.data.record.environmentId !== attestation.environmentId
        || classified.data.record.projectId !== attestation.projectId
      ) {
        throw new CloudAuthorityError(503);
      }
      return classified.data;
    }
    case "work_project_classification_clear": {
      const body = parsed(WorkPhoneProjectClassificationClearRequestSchema, rest);
      const result = await rpc("work_project_classification_clear", {
        p_owner: owner,
        p_device_service: body.deviceServiceId,
        p_environment_id: body.environmentId,
        p_project_id: body.projectId,
      });
      const reply = answered(WorkPhoneProjectClassificationClearResponseSchema, result, body.deviceServiceId);
      if (reply.environmentId !== body.environmentId || reply.projectId !== body.projectId) {
        throw new CloudAuthorityError(503);
      }
      return reply;
    }
    case "work_project_classifications_read": {
      const body = parsed(WorkPhoneProjectClassificationsReadRequestSchema, rest);
      const result = await rpc("work_project_classifications_read", {
        p_owner: owner,
        p_device_service: body.deviceServiceId,
        ...(body.environmentId !== undefined ? { p_environment_id: body.environmentId } : {}),
      });
      return answered(WorkPhoneProjectClassificationsReadResponseSchema, result, body.deviceServiceId);
    }
    // ── REQ-SPACE-WORK-SPLIT-01 Phase 2 (atum.work-route/1.8) ──
    // 1. work_floor_read: Personal read, owner bearer only, EXEMPT from company rollout & entitlement (R4-2).
    case "work_floor_read": {
      const body = parsed(CompanyWorkFloorReadRequestSchema, rest);
      const result = await rpc("work_floor_read", {
        p_owner: owner,
        p_device_service: body.deviceServiceId,
      });
      return answered(CompanyWorkFloorReadResponseSchema, result, body.deviceServiceId);
    }
  }

  // Only the ten company operations need the Company Work handler's verification helpers.
  const { isAllowedCompanyWorkEndpoint, verifyCompanyWorkEnvironmentSignature, verifyCompanyWorkP256Signature } =
    await import("./company-work.ts");
  switch (operation) {
    // 2. company_work_host_designate: first designation & in-place resume (§4.2).
    case "company_work_host_designate": {
      await requireCompanyWorkRolloutAndEntitlement(rpc, owner, workPhoneOptions);
      const body = parseCompanyWorkInput(CompanyWorkHostDesignateRequestSchema, rest);
      const nowSec = Math.floor((workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now()) / 1000);
      if (Math.abs(nowSec - body.request.iat) > COMPANY_WORK_LIMITS.hostProofIatWindowSeconds) {
        throw new CompanyWorkOperationError("bad_signature");
      }
      const deviceRaw = await rpc("work_phone_device_identity", {
        p_owner: owner,
        p_device_service: body.request.deviceServiceId,
      });
      const device = deviceIdentityRow.safeParse(deviceRaw);
      if (
        !device.success
        || device.data.deviceServiceId !== body.request.deviceServiceId
        || device.data.state !== "active"
        || device.data.enrollmentEpoch !== body.request.enrollmentEpoch
      ) {
        throw new CompanyWorkOperationError("device_not_registered");
      }
      if (!verifyCompanyWorkP256Signature(device.data.identityKey, "DesignateRequest", body.request, body.signature)) {
        throw new CompanyWorkOperationError("bad_signature");
      }
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_host_designate", {
          p_owner: owner,
          p_request: body.request,
          p_verified_key_id: device.data.identityKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkHostDesignateResponseSchema, result);
    }
    // 3. company_work_host_statement_set: host-proofed + double-signed statement (§4.2, §6.4).
    case "company_work_host_statement_set": {
      const nowMs = workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now();
      const nowSec = Math.floor(nowMs / 1000);
      const { device, proof } = await requireEntitledCompanyWorkHostProof(
        rpc,
        owner,
        "company_work_host_statement_set",
        rest,
        nowSec,
        workPhoneOptions,
      );
      const body = parseCompanyWorkInput(CompanyWorkHostStatementSetRequestSchema, rest);
      const { statement, signature, environmentSig } = body;
      if (!isAllowedCompanyWorkEndpoint(statement.endpoint, process.env, workPhoneOptions.allowedEndpointSuffixes)) {
        throw new CompanyWorkOperationError("bad_signature");
      }
      if (statement.expiresAt <= nowMs) {
        throw new CompanyWorkOperationError("stale_binding");
      }
      if (!verifyCompanyWorkP256Signature(device.identityKey, "HostStatement", statement, signature)) {
        throw new CompanyWorkOperationError("bad_signature");
      }
      if (!verifyCompanyWorkEnvironmentSignature(statement.environmentKeyPem, statement, environmentSig)) {
        throw new CompanyWorkOperationError("bad_signature");
      }
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_statement_set", {
          p_owner: owner,
          p_statement: statement,
          p_signature: signature,
          p_environment_signature: environmentSig,
          p_proof: proof,
          p_verified_key_id: device.identityKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkHostStatementSetResponseSchema, result);
    }
    // 4. company_work_host_sync: host-proofed (§4.5, §6.4).
    case "company_work_host_sync": {
      const nowSec = Math.floor((workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now()) / 1000);
      const { device, proof } = await requireEntitledCompanyWorkHostProof(
        rpc,
        owner,
        "company_work_host_sync",
        rest,
        nowSec,
        workPhoneOptions,
      );
      const body = parseCompanyWorkInput(CompanyWorkHostSyncRequestSchema, rest);
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_host_sync", {
          p_owner: owner,
          p_link_epoch: body.linkEpoch,
          p_last_applied_seq: body.lastAppliedSeq,
          p_proof: proof,
          p_verified_key_id: device.identityKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkHostSyncResponseSchema, result);
    }
    // 5. company_work_ticket_redeem: host-proofed (§6.3, §6.4).
    case "company_work_ticket_redeem": {
      const nowSec = Math.floor((workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now()) / 1000);
      const { device, proof } = await requireEntitledCompanyWorkHostProof(
        rpc,
        owner,
        "company_work_ticket_redeem",
        rest,
        nowSec,
        workPhoneOptions,
      );
      const body = parseCompanyWorkInput(CompanyWorkTicketRedeemRequestSchema, rest);
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_ticket_redeem", {
          p_owner: owner,
          p_ticket: body.ticketId,
          p_digest: body.actionDigest,
          p_recover: body.recover,
          p_proof: proof,
          p_verified_key_id: device.identityKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkTicketRedeemResponseSchema, result);
    }
    // 6. company_work_ticket_settle: host-proofed (§6.3, §6.4).
    case "company_work_ticket_settle": {
      const nowSec = Math.floor((workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now()) / 1000);
      const { device, proof } = await requireEntitledCompanyWorkHostProof(
        rpc,
        owner,
        "company_work_ticket_settle",
        rest,
        nowSec,
        workPhoneOptions,
      );
      const body = parseCompanyWorkInput(CompanyWorkTicketSettleRequestSchema, rest);
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_ticket_settle", {
          p_owner: owner,
          p_ticket: body.ticketId,
          p_outcome: body.hostReportedOutcome,
          p_reported_at: body.hostReportedAt,
          p_proof: proof,
          p_verified_key_id: device.identityKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkTicketSettleResponseSchema, result);
    }
    // 7. company_work_run_open: host-proofed (§6.4, §7.3).
    case "company_work_run_open": {
      const nowSec = Math.floor((workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now()) / 1000);
      const { device, proof } = await requireEntitledCompanyWorkHostProof(
        rpc,
        owner,
        "company_work_run_open",
        rest,
        nowSec,
        workPhoneOptions,
      );
      const body = parseCompanyWorkInput(CompanyWorkRunOpenRequestSchema, rest);
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_run_open", {
          p_owner: owner,
          p_thread: body.thread,
          p_run: body.run,
          p_origin: body.origin,
          p_ceiling: body.ceilingMicroProtons,
          p_proof: proof,
          p_verified_key_id: device.identityKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkRunOpenResponseSchema, result);
    }
    // 8. company_work_run_close: host-proofed; EXEMPT from rollout flag so already-open runs can settle (§10.2).
    case "company_work_run_close": {
      const nowSec = Math.floor((workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now()) / 1000);
      const { device, proof } = await verifyCompanyWorkHostProof(
        rpc,
        owner,
        "company_work_run_close",
        rest,
        nowSec,
      );
      const body = parseCompanyWorkInput(CompanyWorkRunCloseRequestSchema, rest);
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_run_close", {
          p_owner: owner,
          p_reservation: body.reservationId,
          p_reason: body.reason,
          p_proof: proof,
          p_verified_key_id: device.identityKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkRunCloseResponseSchema, result);
    }
    // 9. company_work_cleanup_claim: claimant's device; EXEMPT from rollout flag (§9.5, §10.2).
    case "company_work_cleanup_claim": {
      const body = parseCompanyWorkInput(CompanyWorkCleanupClaimRequestSchema, rest);
      const nowSec = Math.floor((workPhoneOptions.nowMs ? workPhoneOptions.nowMs() : Date.now()) / 1000);
      if (Math.abs(nowSec - body.claim.iat) > COMPANY_WORK_LIMITS.hostProofIatWindowSeconds) {
        throw new CompanyWorkOperationError("bad_signature");
      }
      const deviceRaw = await rpc("work_phone_device_identity", {
        p_owner: owner,
        p_device_service: body.claim.claimant.deviceServiceId,
      });
      const device = deviceIdentityRow.safeParse(deviceRaw);
      if (
        !device.success
        || device.data.deviceServiceId !== body.claim.claimant.deviceServiceId
        || device.data.state !== "active"
        || device.data.enrollmentEpoch !== body.claim.claimant.enrollmentEpoch
      ) {
        throw new CompanyWorkOperationError("device_not_registered");
      }
      if (!verifyCompanyWorkP256Signature(device.data.identityKey, "CleanupClaim", body.claim, body.signature)) {
        throw new CompanyWorkOperationError("bad_signature");
      }
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_cleanup_claim", {
          p_owner: owner,
          p_claim: body.claim,
          p_verified_key_id: device.data.identityKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkCleanupClaimResponseSchema, result);
    }
    // 10. company_work_cleanup_receipt: claimant's device; EXEMPT from rollout flag (§9.5, §10.2, R4-1).
    case "company_work_cleanup_receipt": {
      const body = parseCompanyWorkInput(CompanyWorkCleanupReceiptRequestSchema, rest);
      const listRaw = await rpc("device_services_list", { p_owner: owner });
      const activeIds =
        listRaw && typeof listRaw === "object" && !Array.isArray(listRaw) && Array.isArray((listRaw as { deviceServices?: unknown }).deviceServices)
          ? ((listRaw as { deviceServices: Array<Record<string, unknown>> }).deviceServices)
            .filter((row) => row && row.state === "active" && typeof row.deviceServiceId === "string" && UUID.test(row.deviceServiceId))
            .map((row) => row.deviceServiceId as string)
          : [];
      let verifiedKeyId: string | null = null;
      for (let i = 0; i < activeIds.length && !verifiedKeyId; i += 6) {
        const chunk = activeIds.slice(i, i + 6);
        const devices = await Promise.all(
          chunk.map((deviceServiceId) => rpc("work_phone_device_identity", {
            p_owner: owner,
            p_device_service: deviceServiceId,
          })),
        );
        for (const deviceRaw of devices) {
          const device = deviceIdentityRow.safeParse(deviceRaw);
          if (
            device.success
            && device.data.state === "active"
            && verifyCompanyWorkP256Signature(device.data.identityKey, "CleanupReceipt", body.receipt, body.signature)
          ) {
            verifiedKeyId = device.data.identityKeyId;
            break;
          }
        }
      }
      if (!verifiedKeyId) {
        throw new CompanyWorkOperationError("bad_signature");
      }
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_cleanup_receipt", {
          p_owner: owner,
          p_receipt: body.receipt,
          p_verified_key_id: verifiedKeyId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkCleanupReceiptResponseSchema, result);
    }
    // 11. company_work_cleanup_status: content-free; EXEMPT from rollout flag (§9.5, §10.2).
    case "company_work_cleanup_status": {
      const body = parseCompanyWorkInput(CompanyWorkCleanupStatusRequestSchema, rest);
      const result = unwrapCompanyWorkOpResult(
        await rpc("company_work_cleanup_status", {
          p_owner: owner,
          p_home: body.homeId,
        }),
      );
      return parseCompanyWorkOutput(CompanyWorkCleanupStatusResponseSchema, result);
    }
  }
}

/**
 * The optional `work` block of each device record (an additive minor of device-service). Absent means "Work is not
 * ready on this Mac" and is the safe reading, so a failure here never turns into a Work block and never fails the
 * Mac list the app depends on: the list is returned as it was.
 */
export async function withWorkFacts(rpc: Rpc, owner: string, list: { deviceServices: Record<string, unknown>[] }): Promise<{ deviceServices: Record<string, unknown>[] }> {
  let facts: Record<string, unknown>;
  try {
    const result = await rpc("device_service_work_facts_list", { p_owner: owner });
    const read = z.object({ work: z.record(uuid, WorkEnrollmentFactsSchema) }).strict().safeParse(result);
    if (!read.success) return list;
    facts = read.data.work;
  } catch { return list; }
  return { ...list, deviceServices: list.deviceServices.map(record =>
    typeof record.deviceServiceId === "string" && facts[record.deviceServiceId] !== undefined ? { ...record, work: facts[record.deviceServiceId] } : record) };
}

const hostRow = z.object({
  deviceServiceId: uuid, accountId: uuid, routeEpoch: z.number().int().min(1), work: WorkEnrollmentFactsSchema,
  agentGeneration: z.number().int().min(1), mintedAt: safe, expiresAt: safe,
  sealedGrant: z.string().min(40).max(4400), keyVersion: z.number().int().min(1),
}).strict();
const hostRead = z.object({ owner: uuid, agent: uuid, enrollments: z.array(hostRow).max(64) }).strict();

/**
 * work.agent.enrollment, platform to agent. SQL checks the agent's own live runtime credential (the one the Matrix
 * token and the Google broker use) and returns the SEALED grants of its announced, non-removed place on each open
 * Mac. The grants are opened here, in memory, for this one reply: never logged, never stored, never in an error.
 * One enrollment per Mac, each exactly work.agent.enrollment; a row that fails the contract is dropped and the
 * rest are served (an agent that cannot reach one Mac can still reach another), but a reply SQL got wrong as a
 * whole is a 503.
 */
export function workAgentEnrollments(rpc: Rpc, env: Record<string, string | undefined>, providerCustody: (env: Record<string, string | undefined>) => ProviderCustody | null) {
  return async (credential: string): Promise<{ enrollments: unknown[] }> => {
    const raw = await rpc("agent_runtime_work_enrollments", { p_credential: credential });
    const read = hostRead.safeParse(raw);
    if (!read.success) throw new CloudAuthorityError(503);
    if (read.data.enrollments.length === 0) return { enrollments: [] };
    const custody = providerCustody(env);
    if (!custody) throw new CloudAuthorityError(503, "unavailable");
    const enrollments: unknown[] = [];
    for (const row of read.data.enrollments) {
      let grant: string;
      try { grant = openProviderKey(row.sealedGrant, custody, "work_grant", workGrantAad(read.data.owner, row.deviceServiceId, read.data.agent)); }
      catch { continue; } // a damaged or foreign envelope serves nothing for this Mac
      const enrollment = WorkAgentEnrollmentSchema.safeParse({
        workUrl: row.work.workUrl, gateId: row.work.gateId, agentPrincipal: read.data.agent,
        // The first listed Client ID is the one cloud computers hold; a second appears only during a rotation (docs/operations/work-route.md).
        accessClientId: row.work.accessClientIds[0], grant, agentGeneration: row.agentGeneration,
        mintedAt: row.mintedAt, expiresAt: row.expiresAt, launchDeadlineSeconds: WORK_PROVISIONAL.launchDeadlineSeconds,
      });
      if (enrollment.success && row.work.gateId.accountId === read.data.owner && row.work.gateId.deviceServiceId === row.deviceServiceId) enrollments.push(enrollment.data);
    }
    return { enrollments };
  };
}

export const t3McpServerRow = t3McpExpiry.extend({
  url: t3McpUrl, sealedCredential: z.string(), keyVersion: z.number().int().positive(),
});
const t3McpHostRead = z.object({
  owner: uuid,
  servers: z.array(z.unknown()).max(16),
}).strict();

const PARTIAL_READ_FAILURE = Symbol("atum.work.partialReadFailure");

function markPartialReadFailure<T extends object>(result: T): T {
  Object.defineProperty(result, PARTIAL_READ_FAILURE, { value: true, enumerable: false });
  return result;
}

export function hasPartialReadFailure(result: unknown): boolean {
  return typeof result === "object" && result !== null && (result as Record<PropertyKey, unknown>)[PARTIAL_READ_FAILURE] === true;
}

export interface T3McpServer {
  deviceServiceId: string;
  url: string;
  credential: string;
  expiresAt: number;
}

export function openWorkServer(
  { deviceServiceId, url, expiresAt, sealedCredential }: z.infer<typeof t3McpServerRow>,
  owner: string, custody: ProviderCustody,
): T3McpServer {
  if (expiresAt <= Date.now()) throw new CloudAuthorityError(503, "unavailable");
  const aad = t3McpAad(owner, deviceServiceId, url, expiresAt);
  const credential = openProviderKey(sealedCredential, custody, "work_t3_mcp", aad);
  return { deviceServiceId, url, expiresAt, credential };
}

/** SQL authorizes the runtime and returns ciphertext. Only Shell can open it. */
export function workT3McpServers(rpc: Rpc, custodyForRead: () => ProviderCustody | null) {
  return async (credential: string, owner: string): Promise<{ servers: T3McpServer[] }> => {
    const read = t3McpHostRead.safeParse(await rpc("agent_runtime_t3_mcp_servers", { p_credential: credential }));
    if (!read.success || read.data.owner !== owner) throw new CloudAuthorityError(503);
    const servers: T3McpServer[] = [];
    let custody: ProviderCustody | null = null;
    let malformed = 0;
    let unopenable = 0;
    for (const raw of read.data.servers) {
      const parsed = t3McpServerRow.safeParse(raw);
      if (!parsed.success) {
        malformed++;
        continue;
      }
      const { expiresAt } = parsed.data;
      if (expiresAt <= Date.now()) continue;
      custody ??= custodyForRead();
      if (!custody) throw new CloudAuthorityError(503, "unavailable");
      try {
        servers.push(openWorkServer(parsed.data, owner, custody));
      } catch (error) {
        if (!(error instanceof CloudAuthorityError)) throw error;
        unopenable++;
      }
    }
    if (malformed || unopenable) {
      console.warn("Work relay discovery skipped invalid publications", { malformed, unopenable });
      if (!servers.length) throw new CloudAuthorityError(503, "unavailable");
      return markPartialReadFailure({ servers });
    }
    return { servers };
  };
}

const settlementsRead = z.object({
  owner: uuid, agent: uuid, settlements: z.array(z.unknown()).max(64),
}).strict();

/**
 * work.agent.settlements, platform to agent: the agent's own recent settlement reports, read the way work.agent.enrollment
 * is (the read names nothing). SQL checks the agent's own live runtime credential and returns only that agent's reports on
 * that owner's Macs, newest first (content-free: no thread, no text; the Mac's revocation id stays on the platform). A row
 * that fails the contract is dropped and the rest are served; a reply SQL got wrong as a whole is a 503. Absence of a
 * settlement is never proof that nothing was stopped.
 */
export function workAgentSettlements(rpc: Rpc) {
  return async (credential: string): Promise<{ settlements: unknown[] }> => {
    const raw = await rpc("agent_runtime_work_settlements", { p_credential: credential });
    const read = settlementsRead.safeParse(raw);
    if (!read.success) throw new CloudAuthorityError(503);
    const settlements: unknown[] = [];
    for (const row of read.data.settlements) {
      const settlement = WorkSettlementSchema.safeParse(row);
      if (settlement.success) settlements.push(settlement.data);
    }
    return { settlements };
  };
}

const subscriptionsRead = z.object({
  owner: uuid, agent: uuid, subscriptions: z.array(z.unknown()).max(WORK_CONSENT_DEVICES_MAX * WORK_RELAY_PLANS_16.length),
}).strict();
const openCodeGoSubscription = z.object({ provider: z.literal(WORK_RELAY_OPENCODE_GO_PLAN) });

/**
 * work.agent.subscriptions, platform to agent (atum.work-route/1.2): the agent's own consent view on its owner's Macs, read the way
 * work.agent.enrollment is (the read names nothing). SQL checks the agent's own live runtime credential and returns one entry per Mac of the
 * owner with a Work route. A row that fails the contract is dropped and the rest are served; a reply SQL got wrong as a whole is a 503. The
 * answer is advice that spares a doomed request: the Mac's own check is the enforcement.
 */
export function workAgentSubscriptions(rpc: Rpc, supportsOpenCodeGo = false) {
  return async (credential: string): Promise<{ subscriptions: unknown[] }> => {
    const raw = await rpc("agent_runtime_work_subscriptions", { p_credential: credential });
    const read = subscriptionsRead.safeParse(raw);
    if (!read.success) throw new CloudAuthorityError(503);
    const visible = supportsOpenCodeGo ? read.data.subscriptions
      : read.data.subscriptions.filter(row => !openCodeGoSubscription.safeParse(row).success);
    const plans = supportsOpenCodeGo ? WORK_RELAY_PLANS_16 : WORK_PLAN_PROVIDERS;
    if (visible.length > WORK_CONSENT_DEVICES_MAX * plans.length) throw new CloudAuthorityError(503);
    const subscriptions: unknown[] = [];
    let malformed = 0;
    for (const row of visible) {
      const entry = (supportsOpenCodeGo ? WorkRelayAgentSubscription16Schema : WorkRelayAgentSubscriptionSchema).safeParse(row);
      if (entry.success) subscriptions.push(entry.data);
      else malformed++;
    }
    return malformed ? markPartialReadFailure({ subscriptions }) : { subscriptions };
  };
}

/** 1.3: selected plan/model, scoped by the same live agent credential as subscriptions. */
export function workAgentSelection(rpc: Rpc, supportsOpenCodeGo = false) {
  return async (credential: string) => {
    const result = z.object({selection:WorkRelayStoredSelectionSchema.nullable()}).strict().safeParse(
      await rpc("agent_runtime_work_selection",{p_credential:credential}));
    if (!result.success) throw new CloudAuthorityError(503);
    if (!supportsOpenCodeGo && result.data.selection?.plan === WORK_RELAY_OPENCODE_GO_PLAN) return { selection: null };
    return result.data;
  };
}
