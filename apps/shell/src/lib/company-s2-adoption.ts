import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIReply,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";
import type { MasAuthority } from "./matrix-authority.ts";
import { UUID_LOWER_RE, exactKeys as hasExactKeys, findForbiddenHeader, isPlainObject as isObject } from "./http-guards.ts";

export const COMPANY_S2_ADOPTION_PROFILE = "atum.company-s2-adoption/1" as const;

export const COMPANY_S2_ADOPTION_STATES = [
  "unplanned",
  "planned",
  "freezing",
  "drained",
  "switching",
  "adopted",
  "repair_required",
  "aborted",
] as const;
export type CompanyS2AdoptionState = (typeof COMPANY_S2_ADOPTION_STATES)[number];

export const COMPANY_S2_ADOPTION_MODES = ["fresh", "retained"] as const;
export type CompanyS2AdoptionMode = (typeof COMPANY_S2_ADOPTION_MODES)[number];

const UUID = UUID_LOWER_RE;
const SHA256_HEX = /^[0-9a-f]{64}$/u;
const ROOM_ID = /^![!-9;-~]{1,255}:[!-~]{1,255}$/u;
const MODEL_ALIAS = /^[A-Za-z0-9._-]{1,128}$/u;
const MAS_SESSION_ID = /^[A-Za-z0-9]{1,255}$/u;

const FORBIDDEN_HEADERS = [
  "origin",
  "cookie",
  "x-atum-actor",
  "x-atum-principal",
  "x-atum-company",
  "x-atum-member",
  "x-atum-owner",
  "x-atum-payer",
  "x-atum-room",
] as const;

type ObjectValue = Record<string, unknown>;

function nonEmptyBoundedString(value: unknown, maxLen: number): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  if (trimmed.length < 1 || trimmed.length > maxLen) return null;
  return trimmed;
}

function safeNonNegativeInt(value: unknown): number | null {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : null;
}

function safePositiveInt(value: unknown): number | null {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 1 ? value : null;
}

export interface CompanyS2AdoptionPlanRequest {
  schemaVersion: 1;
  companyId: string;
  agentPrincipal: string;
  computer: string;
  incarnation: string;
  image: string;
  homeRoot: string;
  credentialBinding: string;
  modelAlias?: string;
  initializeMissingFunding?: boolean;
}

export interface CompanyS2AdoptionScopeRequest {
  schemaVersion: 1;
  companyId: string;
  agentPrincipal: string;
}

export interface CompanyS2AdoptionFundingInitRequest {
  schemaVersion: 1;
  companyId: string;
}

export interface CompanyS2FreshFenceEvidence {
  evidenceId: string;
  drained: true;
  stopped: true;
  credentialsRevoked: true;
  storageFenced: true;
  freshHomeVerified: true;
  legacyHomeEmptyVerified: true;
  oldMasSessionRevokeReadbackVerified: true;
}

export interface CompanyS2RetainedFenceEvidence {
  evidenceId: string;
  drained: true;
  stopped: true;
  credentialsRevoked: true;
  storageFenced: true;
  freshHomeVerified: true;
  legacyHomeFencedVerified: true;
  oldMasSessionRevokeReadbackVerified: true;
  retainedDigest: string;
}

export type CompanyS2AdoptionFenceEvidence =
  | CompanyS2FreshFenceEvidence
  | CompanyS2RetainedFenceEvidence;

export interface CompanyS2AdoptionCommitRequest {
  schemaVersion: 1;
  companyId: string;
  agentPrincipal: string;
  fence: CompanyS2AdoptionFenceEvidence;
}

export interface CompanyS2AdoptionAbortRequest {
  schemaVersion: 1;
  companyId: string;
  agentPrincipal: string;
  reason: string;
}

export interface CompanyS2AdoptionFenceRepairRequest {
  schemaVersion: 1;
  companyId: string;
  agentPrincipal: string;
  action: "fence" | "resume";
  reason: string;
}

export interface CompanyS2AdoptionStatusView {
  schemaVersion: 1;
  companyId: string;
  agentPrincipal: string | null;
  executorId: string | null;
  held: boolean;
  mode: CompanyS2AdoptionMode | null;
  state: CompanyS2AdoptionState;
  modelAlias: string | null;
  defaultChannelId: string | null;
  defaultRoomId: string | null;
  targetComputer: string | null;
  targetIncarnation: string | null;
  fundingInitialized: boolean;
  fundingSnapshot: ObjectValue;
  cutoverState: string | null;
  manifestAdmitted: boolean;
  ratelimitVerified: boolean;
  switchedAt: string | null;
  abortedAt: string | null;
  abortReason: string | null;
  repairReason: string | null;
  legacyPairs: {
    active: number;
    retired: number;
    teardownPending: number;
    teardownComplete: number;
    purged: number;
  };
  runtime: ObjectValue | null;
  inventory: ObjectValue;
  updatedAt: string | null;
}

export interface CompanyS2FundingInitView {
  schemaVersion: 1;
  companyId: string;
  initialized: boolean;
  changed: boolean;
  enabled: boolean;
  payerStopped: boolean;
  taskLimit: number | null;
  companyDailyLimitMicroProtons: number | null;
  requesterDailyLimitMicroProtons: number | null;
  revision: number;
  walletBalanceMicroProtons: number;
}

export interface CompanyS2RetirePairsView {
  schemaVersion: 1;
  companyId: string;
  agentPrincipal: string;
  total: number;
  teardownPending: number;
  teardownComplete: number;
  receipts: ObjectValue[];
}

export function parseCompanyS2AdoptionPlanInput(raw: unknown): CompanyS2AdoptionPlanRequest | null {
  if (!isObject(raw)) return null;
  if (!hasExactKeys(
    raw,
    [
      "schemaVersion",
      "companyId",
      "agentPrincipal",
      "computer",
      "incarnation",
      "image",
      "homeRoot",
      "credentialBinding",
    ],
    ["modelAlias", "initializeMissingFunding"],
  )) {
    return null;
  }
  if (raw.schemaVersion !== 1) return null;
  if (
    typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || typeof raw.agentPrincipal !== "string" || !UUID.test(raw.agentPrincipal)
    || typeof raw.computer !== "string" || !UUID.test(raw.computer)
    || typeof raw.incarnation !== "string" || !UUID.test(raw.incarnation)
  ) {
    return null;
  }
  const image = nonEmptyBoundedString(raw.image, 512);
  const homeRoot = nonEmptyBoundedString(raw.homeRoot, 512);
  const credentialBinding = nonEmptyBoundedString(raw.credentialBinding, 512);
  if (!image || !homeRoot || !credentialBinding) return null;

  let modelAlias: string | undefined;
  if (Object.hasOwn(raw, "modelAlias")) {
    if (typeof raw.modelAlias !== "string" || !MODEL_ALIAS.test(raw.modelAlias)) return null;
    modelAlias = raw.modelAlias;
  }
  let initializeMissingFunding: boolean | undefined;
  if (Object.hasOwn(raw, "initializeMissingFunding")) {
    if (typeof raw.initializeMissingFunding !== "boolean") return null;
    initializeMissingFunding = raw.initializeMissingFunding;
  }

  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    agentPrincipal: raw.agentPrincipal,
    computer: raw.computer,
    incarnation: raw.incarnation,
    image,
    homeRoot,
    credentialBinding,
    ...(modelAlias !== undefined ? { modelAlias } : {}),
    ...(initializeMissingFunding !== undefined ? { initializeMissingFunding } : {}),
  };
}

export function parseCompanyS2AdoptionScopeInput(raw: unknown): CompanyS2AdoptionScopeRequest | null {
  if (!isObject(raw) || !hasExactKeys(raw, ["schemaVersion", "companyId", "agentPrincipal"])) return null;
  if (
    raw.schemaVersion !== 1
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || typeof raw.agentPrincipal !== "string" || !UUID.test(raw.agentPrincipal)
  ) {
    return null;
  }
  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    agentPrincipal: raw.agentPrincipal,
  };
}

export function parseCompanyS2FundingInitInput(raw: unknown): CompanyS2AdoptionFundingInitRequest | null {
  if (!isObject(raw) || !hasExactKeys(raw, ["schemaVersion", "companyId"])) return null;
  if (raw.schemaVersion !== 1 || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)) return null;
  return { schemaVersion: 1, companyId: raw.companyId };
}

export function parseCompanyS2FenceEvidence(raw: unknown): CompanyS2AdoptionFenceEvidence | null {
  if (!isObject(raw)) return null;
  const evidenceId = nonEmptyBoundedString(raw.evidenceId, 200);
  if (
    !evidenceId
    || raw.drained !== true
    || raw.stopped !== true
    || raw.credentialsRevoked !== true
    || raw.storageFenced !== true
    || raw.freshHomeVerified !== true
    || raw.oldMasSessionRevokeReadbackVerified !== true
  ) {
    return null;
  }

  if (Object.hasOwn(raw, "legacyHomeEmptyVerified")) {
    if (!hasExactKeys(raw, [
      "evidenceId",
      "drained",
      "stopped",
      "credentialsRevoked",
      "storageFenced",
      "freshHomeVerified",
      "legacyHomeEmptyVerified",
      "oldMasSessionRevokeReadbackVerified",
    ])) {
      return null;
    }
    if (raw.legacyHomeEmptyVerified !== true) return null;
    return {
      evidenceId,
      drained: true,
      stopped: true,
      credentialsRevoked: true,
      storageFenced: true,
      freshHomeVerified: true,
      legacyHomeEmptyVerified: true,
      oldMasSessionRevokeReadbackVerified: true,
    };
  }

  if (Object.hasOwn(raw, "legacyHomeFencedVerified")) {
    if (!hasExactKeys(raw, [
      "evidenceId",
      "drained",
      "stopped",
      "credentialsRevoked",
      "storageFenced",
      "freshHomeVerified",
      "legacyHomeFencedVerified",
      "oldMasSessionRevokeReadbackVerified",
      "retainedDigest",
    ])) {
      return null;
    }
    if (
      raw.legacyHomeFencedVerified !== true
      || typeof raw.retainedDigest !== "string"
      || !SHA256_HEX.test(raw.retainedDigest)
    ) {
      return null;
    }
    return {
      evidenceId,
      drained: true,
      stopped: true,
      credentialsRevoked: true,
      storageFenced: true,
      freshHomeVerified: true,
      legacyHomeFencedVerified: true,
      oldMasSessionRevokeReadbackVerified: true,
      retainedDigest: raw.retainedDigest,
    };
  }

  return null;
}

export function parseCompanyS2AdoptionCommitInput(raw: unknown): CompanyS2AdoptionCommitRequest | null {
  if (!isObject(raw) || !hasExactKeys(raw, ["schemaVersion", "companyId", "agentPrincipal", "fence"])) return null;
  if (
    raw.schemaVersion !== 1
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || typeof raw.agentPrincipal !== "string" || !UUID.test(raw.agentPrincipal)
  ) {
    return null;
  }
  const fence = parseCompanyS2FenceEvidence(raw.fence);
  if (!fence) return null;
  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    agentPrincipal: raw.agentPrincipal,
    fence,
  };
}

export function parseCompanyS2AdoptionAbortInput(raw: unknown): CompanyS2AdoptionAbortRequest | null {
  if (!isObject(raw) || !hasExactKeys(raw, ["schemaVersion", "companyId", "agentPrincipal", "reason"])) {
    return null;
  }
  const reason = nonEmptyBoundedString(raw.reason, 200);
  if (
    raw.schemaVersion !== 1
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || typeof raw.agentPrincipal !== "string" || !UUID.test(raw.agentPrincipal)
    || !reason
  ) {
    return null;
  }
  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    agentPrincipal: raw.agentPrincipal,
    reason,
  };
}

export function parseCompanyS2AdoptionFenceRepairInput(raw: unknown): CompanyS2AdoptionFenceRepairRequest | null {
  if (!isObject(raw) || !hasExactKeys(raw, ["schemaVersion", "companyId", "agentPrincipal", "action", "reason"])) {
    return null;
  }
  const reason = nonEmptyBoundedString(raw.reason, 200);
  if (
    raw.schemaVersion !== 1
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || typeof raw.agentPrincipal !== "string" || !UUID.test(raw.agentPrincipal)
    || (raw.action !== "fence" && raw.action !== "resume")
    || !reason
  ) {
    return null;
  }
  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    agentPrincipal: raw.agentPrincipal,
    action: raw.action,
    reason,
  };
}

export function parseCompanyS2AdoptionStatus(raw: unknown, expectedCompanyId?: string): CompanyS2AdoptionStatusView | null {
  if (!isObject(raw)) return null;
  if (!hasExactKeys(raw, [
    "schemaVersion",
    "companyId",
    "agentPrincipal",
    "executorId",
    "held",
    "mode",
    "state",
    "modelAlias",
    "defaultChannelId",
    "defaultRoomId",
    "targetComputer",
    "targetIncarnation",
    "fundingInitialized",
    "fundingSnapshot",
    "cutoverState",
    "manifestAdmitted",
    "ratelimitVerified",
    "switchedAt",
    "abortedAt",
    "abortReason",
    "repairReason",
    "legacyPairs",
    "runtime",
    "inventory",
    "updatedAt",
  ])) {
    return null;
  }
  if (
    raw.schemaVersion !== 1
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || (expectedCompanyId !== undefined && raw.companyId !== expectedCompanyId)
    || (raw.agentPrincipal !== null && (typeof raw.agentPrincipal !== "string" || !UUID.test(raw.agentPrincipal)))
    || (raw.executorId !== null && (typeof raw.executorId !== "string" || !UUID.test(raw.executorId)))
    || typeof raw.held !== "boolean"
    || (raw.mode !== null && !(COMPANY_S2_ADOPTION_MODES as readonly string[]).includes(String(raw.mode)))
    || !(COMPANY_S2_ADOPTION_STATES as readonly string[]).includes(String(raw.state))
    || (raw.modelAlias !== null && typeof raw.modelAlias !== "string")
    || (raw.defaultChannelId !== null && (typeof raw.defaultChannelId !== "string" || !UUID.test(raw.defaultChannelId)))
    || (raw.defaultRoomId !== null && (typeof raw.defaultRoomId !== "string" || !ROOM_ID.test(raw.defaultRoomId)))
    || (raw.targetComputer !== null && (typeof raw.targetComputer !== "string" || !UUID.test(raw.targetComputer)))
    || (raw.targetIncarnation !== null && (typeof raw.targetIncarnation !== "string" || !UUID.test(raw.targetIncarnation)))
    || typeof raw.fundingInitialized !== "boolean"
    || !isObject(raw.fundingSnapshot)
    || (raw.cutoverState !== null && typeof raw.cutoverState !== "string")
    || typeof raw.manifestAdmitted !== "boolean"
    || typeof raw.ratelimitVerified !== "boolean"
    || (raw.switchedAt !== null && typeof raw.switchedAt !== "string")
    || (raw.abortedAt !== null && typeof raw.abortedAt !== "string")
    || (raw.abortReason !== null && typeof raw.abortReason !== "string")
    || (raw.repairReason !== null && typeof raw.repairReason !== "string")
    || !isObject(raw.legacyPairs)
    || !hasExactKeys(raw.legacyPairs, ["active", "retired", "teardownPending", "teardownComplete", "purged"])
    || (raw.runtime !== null && !isObject(raw.runtime))
    || !isObject(raw.inventory)
    || (raw.updatedAt !== null && typeof raw.updatedAt !== "string")
  ) {
    return null;
  }
  const active = safeNonNegativeInt(raw.legacyPairs.active);
  const retired = safeNonNegativeInt(raw.legacyPairs.retired);
  const teardownPending = safeNonNegativeInt(raw.legacyPairs.teardownPending);
  const teardownComplete = safeNonNegativeInt(raw.legacyPairs.teardownComplete);
  const purged = safeNonNegativeInt(raw.legacyPairs.purged);
  if (active === null || retired === null || teardownPending === null || teardownComplete === null || purged === null) {
    return null;
  }

  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    agentPrincipal: raw.agentPrincipal,
    executorId: raw.executorId,
    held: raw.held,
    mode: raw.mode as CompanyS2AdoptionMode | null,
    state: raw.state as CompanyS2AdoptionState,
    modelAlias: raw.modelAlias,
    defaultChannelId: raw.defaultChannelId,
    defaultRoomId: raw.defaultRoomId,
    targetComputer: raw.targetComputer,
    targetIncarnation: raw.targetIncarnation,
    fundingInitialized: raw.fundingInitialized,
    fundingSnapshot: raw.fundingSnapshot,
    cutoverState: raw.cutoverState,
    manifestAdmitted: raw.manifestAdmitted,
    ratelimitVerified: raw.ratelimitVerified,
    switchedAt: raw.switchedAt,
    abortedAt: raw.abortedAt,
    abortReason: raw.abortReason,
    repairReason: raw.repairReason,
    legacyPairs: { active, retired, teardownPending, teardownComplete, purged },
    runtime: raw.runtime,
    inventory: raw.inventory,
    updatedAt: raw.updatedAt,
  };
}

export function parseCompanyS2FundingInitResult(raw: unknown, expectedCompanyId?: string): CompanyS2FundingInitView | null {
  if (!isObject(raw) || !hasExactKeys(raw, [
    "schemaVersion",
    "companyId",
    "initialized",
    "changed",
    "enabled",
    "payerStopped",
    "taskLimit",
    "companyDailyLimitMicroProtons",
    "requesterDailyLimitMicroProtons",
    "revision",
    "walletBalanceMicroProtons",
  ])) {
    return null;
  }
  const revision = safeNonNegativeInt(raw.revision);
  const balance = safeNonNegativeInt(raw.walletBalanceMicroProtons);
  if (
    raw.schemaVersion !== 1
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || (expectedCompanyId !== undefined && raw.companyId !== expectedCompanyId)
    || typeof raw.initialized !== "boolean"
    || typeof raw.changed !== "boolean"
    || typeof raw.enabled !== "boolean"
    || typeof raw.payerStopped !== "boolean"
    || (raw.taskLimit !== null && safePositiveInt(raw.taskLimit) === null)
    || (raw.companyDailyLimitMicroProtons !== null && safePositiveInt(raw.companyDailyLimitMicroProtons) === null)
    || (raw.requesterDailyLimitMicroProtons !== null && safePositiveInt(raw.requesterDailyLimitMicroProtons) === null)
    || revision === null
    || balance === null
  ) {
    return null;
  }
  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    initialized: raw.initialized,
    changed: raw.changed,
    enabled: raw.enabled,
    payerStopped: raw.payerStopped,
    taskLimit: raw.taskLimit as number | null,
    companyDailyLimitMicroProtons: raw.companyDailyLimitMicroProtons as number | null,
    requesterDailyLimitMicroProtons: raw.requesterDailyLimitMicroProtons as number | null,
    revision,
    walletBalanceMicroProtons: balance,
  };
}

export function parseCompanyS2RetirePairsResult(raw: unknown, expectedCompanyId?: string): CompanyS2RetirePairsView | null {
  if (!isObject(raw) || !hasExactKeys(raw, [
    "schemaVersion",
    "companyId",
    "agentPrincipal",
    "total",
    "teardownPending",
    "teardownComplete",
    "receipts",
  ])) {
    return null;
  }
  const total = safeNonNegativeInt(raw.total);
  const teardownPending = safeNonNegativeInt(raw.teardownPending);
  const teardownComplete = safeNonNegativeInt(raw.teardownComplete);
  if (
    raw.schemaVersion !== 1
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || (expectedCompanyId !== undefined && raw.companyId !== expectedCompanyId)
    || typeof raw.agentPrincipal !== "string" || !UUID.test(raw.agentPrincipal)
    || total === null || teardownPending === null || teardownComplete === null
    || !Array.isArray(raw.receipts) || !raw.receipts.every(isObject)
  ) {
    return null;
  }
  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    agentPrincipal: raw.agentPrincipal,
    total,
    teardownPending,
    teardownComplete,
    receipts: raw.receipts,
  };
}

/**
 * Retained cutover helper: revokes the legacy MAS session and requires an explicit
 * readback confirmation (`personalSessionStatus === "revoked"`) before acknowledging
 * `company_runtime_cutover_legacy_revoked` in SQL.
 */
export async function revokeRetainedLegacySessionWithReadback(deps: {
  rpc: CompanyAIRpc;
  mas: Pick<MasAuthority, "session" | "personalSessionStatus">;
  companyId: string;
  agentPrincipal: string;
}): Promise<{ sessionId: string; cutoverState: string }> {
  if (typeof deps.mas.session !== "function" || typeof deps.mas.personalSessionStatus !== "function") {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  if (!UUID.test(deps.companyId) || !UUID.test(deps.agentPrincipal)) {
    throw new CompanyAIHandlerError(400, "invalid");
  }
  const revoking = await deps.rpc("company_runtime_cutover_legacy_revoking", {
    p_company: deps.companyId,
    p_agent: deps.agentPrincipal,
  });
  if (!isObject(revoking) || typeof revoking.legacySessionId !== "string" || !MAS_SESSION_ID.test(revoking.legacySessionId)) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  const sessionId = revoking.legacySessionId;
  try {
    await deps.mas.session("revoke", { sessionId });
  } catch (error) {
    const status = await deps.mas.personalSessionStatus(sessionId);
    if (status !== "revoked") throw error;
  }
  const readback = await deps.mas.personalSessionStatus(sessionId);
  if (readback !== "revoked") {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  const ack = await deps.rpc("company_runtime_cutover_legacy_revoked", {
    p_company: deps.companyId,
    p_agent: deps.agentPrincipal,
    p_evidence: { sessionId, revokeReadbackVerified: true },
  });
  if (!isObject(ack) || ack.state !== "session_revoked") {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  return { sessionId, cutoverState: "session_revoked" };
}

type AdoptionErrorCode = "invalid" | "denied" | "not_found" | "conflict" | "rollout_held" | "unavailable";

function mapAdoptionError(error: unknown): { status: 400 | 403 | 404 | 409 | 503; code: AdoptionErrorCode } {
  if (error instanceof CompanyAIHandlerError) {
    const status = ([400, 403, 404, 409, 503].includes(error.status) ? error.status : 503) as 400 | 403 | 404 | 409 | 503;
    const code = (error.code === "update_required" ? "unavailable" : error.code) as AdoptionErrorCode;
    return { status, code };
  }
  const message = error instanceof Error ? error.message
    : isObject(error) && typeof error.message === "string" ? error.message : "";
  const code = isObject(error) && typeof error.code === "string" ? error.code : "";
  const status = isObject(error) && typeof error.status === "number" ? error.status : 0;

  if (message.includes("company_rollout_held")) return { status: 403, code: "rollout_held" };
  if (
    code === "PT409"
    || status === 409
    || message.includes("company_adoption_legacy_frozen")
    || message.includes("company_adoption_drain_pending")
    || message.includes("company_adoption_already_switched")
    || message.includes("company_adoption_state_invalid")
    || message.includes("company_adoption_blocked")
    || message.includes("company_adoption_not_planned")
    || message.includes("runtime_ratelimit_pending")
    || message.includes("cutover_")
    || message.includes("company_fresh_")
  ) {
    return { status: 409, code: "conflict" };
  }
  if (status === 400 || message.includes("matrix_invalid")) return { status: 400, code: "invalid" };
  if (status === 403 || message.includes("matrix_denied") || message.includes("runtime_host_denied")) {
    return { status: 403, code: "denied" };
  }
  if (status === 404 || message.includes("matrix_not_found")) return { status: 404, code: "not_found" };
  return { status: 503, code: "unavailable" };
}

/**
 * Thin, strict, fail-closed controller for S2 company adoption (`0673`).
 * Authenticates and scopes each operation via `company_s2_adoption_controller`,
 * rejects forged actor/company/payer headers and extra keys, and never writes for held scopes.
 */
export function companyS2AdoptionController(
  serviceRpc: CompanyAIRpc,
  enabled: () => boolean,
  mas?: Pick<MasAuthority, "session" | "personalSessionStatus">,
) {
  return async (request: Request, path: readonly string[]): Promise<Response> => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (findForbiddenHeader(request.headers, FORBIDDEN_HEADERS)) {
        throw new CompanyAIHandlerError(403, "denied");
      }
      const { controller, digest } = companyAIControllerCredentials(request);
      if (path.length !== 1) throw new CompanyAIHandlerError(400, "invalid");
      const action = path[0]!;

      // Authorization and execution share one database transaction. Never dispatch
      // a client-supplied operation name or an unscoped service-role call.
      const rpc: CompanyAIRpc = (operation, args) => serviceRpc("company_s2_adoption_controller", {
        p_controller: controller,
        p_credential_digest: digest,
        p_operation: operation,
        p_args: args,
      });

      const url = new URL(request.url);
      if (action === "status") {
        if (request.method !== "GET" || (await request.text()).length !== 0) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const keys = [...url.searchParams.keys()];
        if (
          keys.some(k => k !== "companyId" && k !== "agentPrincipal")
          || url.searchParams.getAll("companyId").length !== 1
          || url.searchParams.getAll("agentPrincipal").length > 1
        ) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const companyId = url.searchParams.get("companyId") ?? "";
        const agentPrincipal = url.searchParams.get("agentPrincipal");
        if (!UUID.test(companyId) || (agentPrincipal !== null && !UUID.test(agentPrincipal))) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const raw = await rpc("company_s2_adoption_status", {
          p_company: companyId,
          p_agent: agentPrincipal,
        });
        const parsed = parseCompanyS2AdoptionStatus(raw, companyId);
        if (!parsed) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, adoption: parsed });
      }

      if (request.method !== "POST" || url.search) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const body = await companyAIBody(request, 16_384);

      if (action === "funding-init") {
        const input = parseCompanyS2FundingInitInput(body);
        if (!input) throw new CompanyAIHandlerError(400, "invalid");
        const raw = await rpc("company_s2_adoption_funding_initialize", { p_company: input.companyId });
        const parsed = parseCompanyS2FundingInitResult(raw, input.companyId);
        if (!parsed) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, funding: parsed });
      }

      if (action === "plan") {
        const input = parseCompanyS2AdoptionPlanInput(body);
        if (!input) throw new CompanyAIHandlerError(400, "invalid");
        const raw = await rpc("company_s2_adoption_plan", {
          p_company: input.companyId,
          p_agent: input.agentPrincipal,
          p_input: {
            schemaVersion: 1,
            computer: input.computer,
            incarnation: input.incarnation,
            image: input.image,
            homeRoot: input.homeRoot,
            credentialBinding: input.credentialBinding,
            ...(input.modelAlias !== undefined ? { modelAlias: input.modelAlias } : {}),
            ...(input.initializeMissingFunding !== undefined
              ? { initializeMissingFunding: input.initializeMissingFunding }
              : {}),
          },
        });
        const parsed = parseCompanyS2AdoptionStatus(raw, input.companyId);
        if (!parsed) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, adoption: parsed });
      }

      if (action === "freeze" || action === "drain" || action === "begin-switch") {
        const input = parseCompanyS2AdoptionScopeInput(body);
        if (!input) throw new CompanyAIHandlerError(400, "invalid");
        const rpcName = action === "freeze"
          ? "company_s2_adoption_freeze"
          : action === "drain"
            ? "company_s2_adoption_drain"
            : "company_s2_adoption_begin_switch";
        const raw = await rpc(rpcName, {
          p_company: input.companyId,
          p_agent: input.agentPrincipal,
        });
        const parsed = parseCompanyS2AdoptionStatus(raw, input.companyId);
        if (!parsed || parsed.agentPrincipal !== input.agentPrincipal || parsed.held) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        if (action === "begin-switch" && parsed.mode === "retained" && parsed.state === "switching"
          && (parsed.cutoverState === "begun" || parsed.cutoverState === "session_revoking")) {
          if (!mas) throw new CompanyAIHandlerError(503, "unavailable");
          const { cutoverState } = await revokeRetainedLegacySessionWithReadback({ rpc, mas, ...input });
          return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, adoption: { ...parsed, cutoverState } });
        }
        return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, adoption: parsed });
      }

      if (action === "commit-switch") {
        const input = parseCompanyS2AdoptionCommitInput(body);
        if (!input) throw new CompanyAIHandlerError(400, "invalid");
        const raw = await rpc("company_s2_adoption_commit_switch", {
          p_company: input.companyId,
          p_agent: input.agentPrincipal,
          p_fence: input.fence,
        });
        const parsed = parseCompanyS2AdoptionStatus(raw, input.companyId);
        if (!parsed) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, adoption: parsed });
      }

      if (action === "abort") {
        const input = parseCompanyS2AdoptionAbortInput(body);
        if (!input) throw new CompanyAIHandlerError(400, "invalid");
        const raw = await rpc("company_s2_adoption_abort", {
          p_company: input.companyId,
          p_agent: input.agentPrincipal,
          p_reason: input.reason,
        });
        const parsed = parseCompanyS2AdoptionStatus(raw, input.companyId);
        if (!parsed) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, adoption: parsed });
      }

      if (action === "fence-repair") {
        const input = parseCompanyS2AdoptionFenceRepairInput(body);
        if (!input) throw new CompanyAIHandlerError(400, "invalid");
        const raw = await rpc("company_s2_adoption_fence_repair", {
          p_company: input.companyId,
          p_agent: input.agentPrincipal,
          p_action: input.action,
          p_reason: input.reason,
        });
        const parsed = parseCompanyS2AdoptionStatus(raw, input.companyId);
        if (!parsed) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, adoption: parsed });
      }

      if (action === "retire-pairs") {
        const input = parseCompanyS2AdoptionScopeInput(body);
        if (!input) throw new CompanyAIHandlerError(400, "invalid");
        const raw = await rpc("company_s2_adoption_retire_pairs", {
          p_company: input.companyId,
          p_agent: input.agentPrincipal,
        });
        const parsed = parseCompanyS2RetirePairsResult(raw, input.companyId);
        if (!parsed) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply({ profile: COMPANY_S2_ADOPTION_PROFILE, retirements: parsed });
      }

      throw new CompanyAIHandlerError(400, "invalid");
    } catch (error) {
      const { status, code } = mapAdoptionError(error);
      return companyAIReply({ schemaVersion: 1, error: { code } }, status);
    }
  };
}
