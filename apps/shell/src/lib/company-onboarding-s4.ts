import { createHash } from "node:crypto";
import { companyBaseMacEnabled, companyS2RuntimeEnabled } from "./company-work-config.ts";
import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIFailure,
  companyAIReply,
  type CompanyAIDomainIdentity,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";
import { UUID_LOWER_RE, exactKeys, findForbiddenHeader, isPlainObject as isObject } from "./http-guards.ts";

export const COMPANY_S4_ONBOARDING_PROFILE = "atum.company-s4-onboarding/1" as const;

const UUID = UUID_LOWER_RE;
const ROOM = /^![!-9;-~]{1,255}:[!-~]{1,255}$/u;
const USER = /^@[!-9;-~]{1,255}:[!-~]{1,255}$/u;
const EVENT = /^\$[!-~]{1,511}$/u;
const SHA256_HEX = /^[0-9a-f]{64}$/u;
const OWNER_DM_TRANSACTION = /^atum-cos-welcome-[a-f0-9]{32}$/u;
const LOCALES = new Set(["en", "vi", "ja", "zh", "zh-hant"]);
const ACTIONS = new Set(["adopt_s2", "bootstrap_owner_dm", "send_welcome", "recover_send"]);
const INTENT_STATES = new Set(["pending", "claimed", "publishing", "published", "suppressed", "failed"]);
const CONVERGENCE_STATES = new Set([
  "held_legacy",
  "not_applicable",
  "preparing",
  "room_ready_greeting_pending",
  "ready",
  "retry_required",
  "suppressed",
]);
const SUPPRESSION_REASONS = new Set([
  "app_review_hold",
  "bot_disabled",
  "company_retired",
  "owner_inactive",
  "duplicate_greeting",
  "early_user_turn_suppressed",
  "manual_suppress",
]);
const FORBIDDEN_CONTROLLER_HEADERS = [
  "origin",
  "cookie",
  "x-atum-actor",
  "x-atum-principal",
  "x-atum-company",
  "x-atum-channel",
  "x-atum-room",
  "x-atum-agent",
  "x-atum-owner",
  "x-atum-member",
  "x-atum-payer",
] as const;

type ObjectValue = Record<string, unknown>;

export function sha256Utf8(text: string): string {
  return createHash("sha256").update(text, "utf8").digest("hex");
}

export type CompanyS4Locale = "en" | "vi" | "ja" | "zh" | "zh-hant";
export type CompanyS4Action = "adopt_s2" | "bootstrap_owner_dm" | "send_welcome" | "recover_send";

export interface CompanyS4SetupStatus {
  memberCount: number;
  needsInvites: boolean;
  baseMacReady: boolean;
  walletBalanceMicroProtons: number;
  funded: boolean;
}

export interface CompanyOwnerDmOnboardingClaimItem {
  schemaVersion: 1;
  intentId: string;
  leaseId: string;
  leaseExpiresAt: string;
  action: CompanyS4Action;
  state: "claimed" | "publishing";
  attemptCount: number;
  companyId: string;
  companyDisplayName: string;
  defaultChannelId: string;
  agentPrincipal: string;
  executorId: string;
  agentUserId: string | null;
  botDisplayName: string;
  createdByPrincipal: string;
  targetOwnerPrincipal: string;
  ownerUserId: string | null;
  targetAdmissionEpoch: number;
  targetMembershipIncarnation: string | null;
  adoptionState: string;
  multiRoomEligible: boolean;
  dmRoomStatus: string;
  dmOperationId: string | null;
  roomKey: string | null;
  roomId: string | null;
  locale: CompanyS4Locale;
  transactionId: string;
  payloadBody: string | null;
  payloadSha256: string | null;
  sendStartedAt: string | null;
  hasEarlyUserTurn: boolean;
  setupStatus: CompanyS4SetupStatus;
}

export interface CompanyOwnerDmOnboardingStatusView {
  schemaVersion: 1;
  companyId: string;
  eligible: boolean;
  held: boolean;
  isOwner: boolean;
  convergenceState:
    | "held_legacy"
    | "not_applicable"
    | "preparing"
    | "room_ready_greeting_pending"
    | "ready"
    | "retry_required"
    | "suppressed";
  intentState: string | null;
  adoptionState: string | null;
  dmState: string | null;
  roomId: string | null;
  agentUserId: string | null;
  agentDisplayName: string;
  greetingState: string | null;
  firstRunCompleted: boolean;
  canRetry: boolean;
  setupHints: {
    memberCount: number;
    needsInvites: boolean;
    baseMacReady: boolean;
    funded: boolean;
  } | null;
}

// A stored choice can outlive a rollout. Never report it as a working
// reply path while a runtime gate is closed.
function relayAvailable() {
  return companyS2RuntimeEnabled() && companyBaseMacEnabled();
}

function currentSetup<T extends { baseMacReady: boolean }>(setup: T): T {
  return setup.baseMacReady && !relayAvailable() ? { ...setup, baseMacReady: false } : setup;
}

export interface CompanyOwnerDmWelcomeMessage {
  body: string;
  sha256: string;
  locale: CompanyS4Locale;
}

/**
 * Approved deterministic non-model welcome copy for the owner's private CoS DM.
 * Mirrors personal first-run UX (asks one useful question + guides setup with
 * trusted read-only status for invites and Base Mac when available) and works
 * identically for zero-balance companies. Never references personal credentials,
 * personal account markers, or chat-driven role/tool elevation.
 */
export function buildOwnerDmWelcomeMessage(input: {
  locale: CompanyS4Locale;
  botDisplayName: string;
  companyDisplayName: string;
  offerBaseMac?: boolean;
  setupStatus: Pick<CompanyS4SetupStatus, "needsInvites" | "baseMacReady" | "funded">;
}): CompanyOwnerDmWelcomeMessage {
  const bot = input.botDisplayName.trim().slice(0, 80) || "Chief of Staff";
  const company = input.companyDisplayName.trim().slice(0, 120) || "your company";
  const isVi = input.locale === "vi";
  const needsReplySetup = !input.setupStatus.baseMacReady && !input.setupStatus.funded;

  const lines: string[] = [];
  if (isVi) {
    lines.push(`Chào bạn, mình là ${bot} của ${company}.`);
    lines.push(`${company} đang tập trung vào việc gì quan trọng nhất ngay lúc này?`);
    if (input.setupStatus.needsInvites) {
      lines.push("Khi sẵn sàng, bạn có thể mời thêm đồng đội trong phần Cài đặt công ty.");
    }
    if (needsReplySetup) {
      lines.push(input.offerBaseMac === false
        ? "Ví công ty hiện chưa có số dư. Bạn có thể nạp ví để tiếp tục trò chuyện cùng mình."
        : "Ví công ty hiện chưa có số dư. Bạn có thể kết nối Base Mac hoặc nạp ví để tiếp tục trò chuyện cùng mình.");
    }
  } else {
    lines.push(`Hi, I’m ${bot} for ${company}.`);
    lines.push(`What is ${company} focused on right now?`);
    if (input.setupStatus.needsInvites) {
      lines.push("Whenever you’re ready, you can invite your teammates from Company Settings.");
    }
    if (needsReplySetup) {
      lines.push(input.offerBaseMac === false
        ? "Your company wallet has no balance yet. Add funds to continue chatting."
        : "Your company wallet has no balance yet. Connect a Base Mac or add funds to continue chatting.");
    }
  }

  const body = lines.join("\n\n");
  return {
    body,
    sha256: sha256Utf8(body),
    locale: input.locale,
  };
}

function parseClaimItem(value: unknown): CompanyOwnerDmOnboardingClaimItem {
  if (!isObject(value) || !exactKeys(value, [
    "schemaVersion", "intentId", "leaseId", "leaseExpiresAt", "action", "state", "attemptCount",
    "companyId", "companyDisplayName", "defaultChannelId", "agentPrincipal", "executorId",
    "agentUserId", "botDisplayName", "createdByPrincipal", "targetOwnerPrincipal", "ownerUserId",
    "targetAdmissionEpoch", "targetMembershipIncarnation", "adoptionState", "multiRoomEligible",
    "dmRoomStatus", "dmOperationId", "roomKey", "roomId", "locale", "transactionId",
    "payloadBody", "payloadSha256", "sendStartedAt", "hasEarlyUserTurn", "setupStatus",
  ]) || value.schemaVersion !== 1) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  if (
    !UUID.test(String(value.intentId))
    || !UUID.test(String(value.leaseId))
    || typeof value.leaseExpiresAt !== "string"
    || !ACTIONS.has(String(value.action))
    || (value.state !== "claimed" && value.state !== "publishing")
    || typeof value.attemptCount !== "number" || !Number.isSafeInteger(value.attemptCount) || value.attemptCount < 1
    || !UUID.test(String(value.companyId))
    || typeof value.companyDisplayName !== "string" || value.companyDisplayName.length < 1
    || !UUID.test(String(value.defaultChannelId))
    || !UUID.test(String(value.agentPrincipal))
    || !UUID.test(String(value.executorId))
    || (value.agentUserId !== null && !USER.test(String(value.agentUserId)))
    || typeof value.botDisplayName !== "string" || value.botDisplayName.length < 1
    || !UUID.test(String(value.createdByPrincipal))
    || !UUID.test(String(value.targetOwnerPrincipal))
    || (value.ownerUserId !== null && !USER.test(String(value.ownerUserId)))
    || typeof value.targetAdmissionEpoch !== "number" || !Number.isSafeInteger(value.targetAdmissionEpoch) || value.targetAdmissionEpoch < 1
    || (value.targetMembershipIncarnation !== null && !UUID.test(String(value.targetMembershipIncarnation)))
    || typeof value.adoptionState !== "string"
    || typeof value.multiRoomEligible !== "boolean"
    || typeof value.dmRoomStatus !== "string"
    || (value.dmOperationId !== null && !UUID.test(String(value.dmOperationId)))
    || (value.roomKey !== null && !UUID.test(String(value.roomKey)))
    || (value.roomId !== null && !ROOM.test(String(value.roomId)))
    || !LOCALES.has(String(value.locale))
    || value.transactionId !== `atum-cos-welcome-${String(value.intentId).replaceAll("-", "")}`
    || (value.action === "recover_send") !== (value.state === "publishing")
    || (value.payloadBody === null) !== (value.payloadSha256 === null)
    || (value.payloadBody !== null && (typeof value.payloadBody !== "string" || value.payloadBody.length < 1))
    || (value.payloadSha256 !== null && !SHA256_HEX.test(String(value.payloadSha256)))
    || (value.sendStartedAt !== null && typeof value.sendStartedAt !== "string")
    || typeof value.hasEarlyUserTurn !== "boolean"
    || !isObject(value.setupStatus)
    || !exactKeys(value.setupStatus, ["memberCount", "needsInvites", "baseMacReady", "walletBalanceMicroProtons", "funded"])
    || typeof value.setupStatus.memberCount !== "number"
    || typeof value.setupStatus.needsInvites !== "boolean"
    || typeof value.setupStatus.baseMacReady !== "boolean"
    || typeof value.setupStatus.walletBalanceMicroProtons !== "number"
    || typeof value.setupStatus.funded !== "boolean"
  ) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  const item = value as unknown as CompanyOwnerDmOnboardingClaimItem;
  return { ...item, setupStatus: currentSetup(item.setupStatus) };
}

export function parseClaimResponse(raw: unknown): { schemaVersion: 1; items: CompanyOwnerDmOnboardingClaimItem[] } {
  if (!isObject(raw) || !exactKeys(raw, ["schemaVersion", "items"])
    || raw.schemaVersion !== 1 || !Array.isArray(raw.items) || raw.items.length > 100) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  const items = raw.items.map(parseClaimItem);
  if (new Set(items.map(item => item.intentId)).size !== items.length
    || new Set(items.map(item => item.transactionId)).size !== items.length) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  return { schemaVersion: 1, items };
}

export function parseOnboardingStatusView(
  raw: unknown,
  expectedCompanyId: string,
): CompanyOwnerDmOnboardingStatusView {
  if (!isObject(raw) || !exactKeys(raw, [
    "schemaVersion", "companyId", "eligible", "held", "isOwner", "convergenceState",
    "intentState", "adoptionState", "dmState", "roomId", "agentUserId", "agentDisplayName",
    "greetingState", "firstRunCompleted", "canRetry", "setupHints",
  ]) || raw.schemaVersion !== 1 || raw.companyId !== expectedCompanyId) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  if (
    typeof raw.eligible !== "boolean"
    || typeof raw.held !== "boolean"
    || raw.isOwner !== true
    || !CONVERGENCE_STATES.has(String(raw.convergenceState))
    || (raw.intentState !== null && !INTENT_STATES.has(String(raw.intentState)))
    || (raw.adoptionState !== null && typeof raw.adoptionState !== "string")
    || (raw.dmState !== null && typeof raw.dmState !== "string")
    || (raw.roomId !== null && !ROOM.test(String(raw.roomId)))
    || (raw.agentUserId !== null && !USER.test(String(raw.agentUserId)))
    || typeof raw.agentDisplayName !== "string"
    || (raw.greetingState !== null && typeof raw.greetingState !== "string")
    || typeof raw.firstRunCompleted !== "boolean"
    || typeof raw.canRetry !== "boolean"
  ) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  if (raw.setupHints !== null) {
    if (
      !isObject(raw.setupHints)
      || !exactKeys(raw.setupHints, ["memberCount", "needsInvites", "baseMacReady", "funded"])
      || typeof raw.setupHints.memberCount !== "number"
      || typeof raw.setupHints.needsInvites !== "boolean"
      || typeof raw.setupHints.baseMacReady !== "boolean"
      || typeof raw.setupHints.funded !== "boolean"
    ) {
      throw new CompanyAIHandlerError(503, "unavailable");
    }
  }
  const status = raw as unknown as CompanyOwnerDmOnboardingStatusView;
  return status.setupHints ? { ...status, setupHints: currentSetup(status.setupHints) } : status;
}

export interface MatrixOnboardingEvent {
  eventId: string;
  roomId: string;
  sender: string;
  type: string;
  body: string;
  transactionId?: string | null;
  /** Durable content marker survives removal of unsigned transaction_id. */
  intentId?: string | null;
}

export interface CompanyOwnerDmOnboardingMatrixPort {
  /** Authoritative joined Matrix user IDs for the room. */
  roomJoinedMembers(roomId: string): Promise<readonly string[]>;
  /**
   * Recover an ambiguous send by searching the room for an already-delivered event
   * from `senderUserId` carrying `transactionId` or its durable intent marker.
   * Return null only for confirmed absence. Throw on partial history or uncertainty.
   */
  findByTransactionId(
    roomId: string,
    senderUserId: string,
    transactionId: string,
    payloadSha256: string,
  ): Promise<MatrixOnboardingEvent | null>;
  /**
   * Transmit the deterministic non-model welcome via PUT send with stable per-intent
   * `transactionId` and persist `intentId` in event content. Returns the Matrix event ID.
   */
  sendText(params: {
    roomId: string;
    agentUserId: string;
    transactionId: string;
    intentId: string;
    body: string;
  }): Promise<{ eventId: string }>;
  /** Read back the delivered event from Synapse to verify persistence before completion. */
  readEvent(roomId: string, eventId: string): Promise<MatrixOnboardingEvent | null>;
  /**
   * Optional check for whether the human owner already sent an inbound message in the room.
   * Used purely for serialization diagnostics — an early user message is NEVER discarded.
   */
  hasInboundHumanTurn?(roomId: string, ownerUserId: string): Promise<boolean>;
}

export interface CompanyOwnerDmOnboardingWorkerDeps {
  workerId: string;
  rpc: CompanyAIRpc;
  matrix: CompanyOwnerDmOnboardingMatrixPort;
  resumeAdoption: (item: CompanyOwnerDmOnboardingClaimItem) => Promise<{ adopted: boolean; detail?: string }>;
  bootstrapOwnerDm: (item: CompanyOwnerDmOnboardingClaimItem) => Promise<{ roomReady: boolean; detail?: string }>;
  limit?: number;
  leaseSeconds?: number;
  companyId?: string | null;
}

export interface CompanyOwnerDmOnboardingPassOutcome {
  intentId: string;
  companyId: string;
  action: CompanyS4Action;
  result:
    | "published"
    | "recovered_published"
    | "deferred_adoption"
    | "deferred_dm_bootstrap"
    | "deferred_audience_mismatch"
    | "deferred_retry"
    | "suppressed";
  eventId?: string;
  earlyUserTurnObserved?: boolean;
  reason?: string;
}

function sameExactTwoUsers(joined: readonly string[], expectedA: string, expectedB: string): boolean {
  if (expectedA === expectedB) return false;
  const unique = [...new Set(joined)].sort();
  const expected = [expectedA, expectedB].sort();
  return unique.length === 2 && unique[0] === expected[0] && unique[1] === expected[1];
}

function verifyReadbackEvent(
  event: MatrixOnboardingEvent | null,
  expected: { roomId: string; senderUserId: string; payloadSha256: string;
    eventId: string; transactionId: string; intentId: string },
): event is MatrixOnboardingEvent {
  if (!event) return false;
  if (!EVENT.test(event.eventId) || event.eventId !== expected.eventId) return false;
  if (event.transactionId != null && event.transactionId !== expected.transactionId) return false;
  if (event.intentId != null && event.intentId !== expected.intentId) return false;
  if (event.transactionId == null && event.intentId == null) return false;
  if (event.roomId !== expected.roomId) return false;
  if (event.sender !== expected.senderUserId) return false;
  if (event.type !== "m.room.message") return false;
  return sha256Utf8(event.body) === expected.payloadSha256;
}

/**
 * Runs one leased worker pass for S4 owner-DM onboarding:
 *  - resumes S2 adoption when company is not yet multi-room eligible,
 *  - resumes S1 owner-DM bootstrap when room is not yet open,
 *  - recovers ambiguous sends by (sender, room, transactionId/payloadSha256) before retrying,
 *  - verifies exact joined audience = {owner, bot} and SQL ownership/epoch lock before sending,
 *  - sends deterministic non-model localized copy with stable per-intent transactionId,
 *  - persists completion ONLY after verified Synapse event readback,
 *  - serializes cleanly with early inbound user messages without ever discarding them.
 */
export async function runCompanyOwnerDmOnboardingPass(
  deps: CompanyOwnerDmOnboardingWorkerDeps,
): Promise<CompanyOwnerDmOnboardingPassOutcome[]> {
  const claimed = parseClaimResponse(await deps.rpc("company_owner_dm_onboarding_claim", {
    p_worker: deps.workerId,
    p_limit: deps.limit ?? 20,
    p_lease_seconds: deps.leaseSeconds ?? 60,
    p_company: deps.companyId ?? null,
    p_controller: null,
  }));

  const processItem = async (
    item: (typeof claimed.items)[number],
  ): Promise<CompanyOwnerDmOnboardingPassOutcome> => {
    if (item.action === "adopt_s2") {
      try {
        const res = await deps.resumeAdoption(item);
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: res.detail ?? (res.adopted ? "adoption_progressed" : "awaiting_adoption"),
        });
        return {
          intentId: item.intentId,
          companyId: item.companyId,
          action: item.action,
          result: "deferred_adoption",
          ...(res.detail !== undefined ? { reason: res.detail } : {}),
        };
      } catch (err) {
        const reason = err instanceof Error ? err.message.slice(0, 180) : "adoption_error";
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: reason,
        });
        return {
          intentId: item.intentId,
          companyId: item.companyId,
          action: item.action,
          result: "deferred_retry",
          reason,
        };
      }
    }

    if (item.action === "bootstrap_owner_dm") {
      try {
        const res = await deps.bootstrapOwnerDm(item);
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: res.detail ?? (res.roomReady ? "dm_bootstrapped" : "awaiting_owner_dm_open"),
        });
        return {
          intentId: item.intentId,
          companyId: item.companyId,
          action: item.action,
          result: "deferred_dm_bootstrap",
          ...(res.detail !== undefined ? { reason: res.detail } : {}),
        };
      } catch (err) {
        const reason = err instanceof Error ? err.message.slice(0, 180) : "dm_bootstrap_error";
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: reason,
        });
        return {
          intentId: item.intentId,
          companyId: item.companyId,
          action: item.action,
          result: "deferred_retry",
          reason,
        };
      }
    }

    // Both `recover_send` and `send_welcome` require bound roomKey, roomId, agentUserId, ownerUserId.
    if (!item.roomKey || !item.roomId || !item.agentUserId || !item.ownerUserId) {
      await deps.rpc("company_owner_dm_onboarding_release", {
        p_intent_id: item.intentId,
        p_lease_id: item.leaseId,
        p_outcome: "retry",
        p_reason: "missing_room_or_identity",
      });
      return {
        intentId: item.intentId,
        companyId: item.companyId,
        action: item.action,
        result: "deferred_retry",
        reason: "missing_room_or_identity",
      };
    }

    // Ambiguous-send recovery BEFORE any retry (handles session rotation & crash after Matrix send).
    if (item.action === "recover_send") {
      if (!item.payloadBody || !item.payloadSha256 || sha256Utf8(item.payloadBody) !== item.payloadSha256) {
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: "missing_frozen_payload",
        });
        return {
          intentId: item.intentId,
          companyId: item.companyId,
          action: item.action,
          result: "deferred_retry",
          reason: "missing_frozen_payload",
        };
      }

      try {
        const prior = await deps.matrix.findByTransactionId(
          item.roomId,
          item.agentUserId,
          item.transactionId,
          item.payloadSha256,
        );
        if (prior) {
          const verified = await deps.matrix.readEvent(item.roomId, prior.eventId);
          if (verifyReadbackEvent(verified, {
            eventId: prior.eventId,
            transactionId: item.transactionId,
            intentId: item.intentId,
            roomId: item.roomId,
            senderUserId: item.agentUserId,
            payloadSha256: item.payloadSha256,
          })) {
            await deps.rpc("company_owner_dm_onboarding_complete", {
              p_intent_id: item.intentId,
              p_lease_id: item.leaseId,
              p_transaction_id: item.transactionId,
              p_room_id: item.roomId,
              p_event_id: verified.eventId,
              p_sender_user_id: item.agentUserId,
              p_payload_sha256: item.payloadSha256,
              p_readback_verified: true,
            });
            return {
              intentId: item.intentId,
              companyId: item.companyId,
              action: item.action,
              result: "recovered_published",
              eventId: verified.eventId,
              earlyUserTurnObserved: item.hasEarlyUserTurn,
            };
          }
          // A candidate exists. A delayed or conflicting readback is never proof
          // of absence, especially after a Matrix device/session rotation.
          throw new Error("readback_unverified");
        }
      } catch (err) {
        const reason = err instanceof Error ? err.message.slice(0, 180) : "recovery_lookup_error";
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: reason,
        });
        return {
          intentId: item.intentId,
          companyId: item.companyId,
          action: item.action,
          result: "deferred_retry",
          reason,
        };
      }
    }

    // Verify exact joined audience = {ownerUserId, agentUserId} BEFORE mark_publishing / send.
    try {
      const joined = await deps.matrix.roomJoinedMembers(item.roomId);
      if (!sameExactTwoUsers(joined, item.ownerUserId, item.agentUserId)) {
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: "audience_mismatch",
        });
        return {
          intentId: item.intentId,
          companyId: item.companyId,
          action: item.action,
          result: "deferred_audience_mismatch",
          reason: "audience_mismatch",
        };
      }

      // Check early inbound user message purely for serialization awareness (NEVER discard it!).
      const earlyUserTurnObserved = item.hasEarlyUserTurn
        || (deps.matrix.hasInboundHumanTurn
          ? await deps.matrix.hasInboundHumanTurn(item.roomId, item.ownerUserId)
          : false);

      // Use frozen payload if already set; otherwise construct deterministic non-model welcome.
      const welcome = item.payloadBody && item.payloadSha256
        ? { body: item.payloadBody, sha256: item.payloadSha256 }
        : buildOwnerDmWelcomeMessage({
            locale: item.locale,
            botDisplayName: item.botDisplayName,
            companyDisplayName: item.companyDisplayName,
            setupStatus: item.setupStatus,
            offerBaseMac: relayAvailable(),
          });

      // Atomic SQL recheck under lock (ownership, epoch, room open, exact joined audience,
      // no duplicate greeting, payload immutability) and transition to `publishing`.
      const permit = await deps.rpc("company_owner_dm_onboarding_mark_publishing", {
        p_intent_id: item.intentId,
        p_lease_id: item.leaseId,
        p_room_key: item.roomKey,
        p_room_id: item.roomId,
        p_payload_body: welcome.body,
        p_payload_sha256: welcome.sha256,
        p_joined_user_ids: [...new Set(joined)],
      });

      if (!isObject(permit) || permit.schemaVersion !== 1 || permit.state !== "publishing"
        || permit.intentId !== item.intentId || permit.transactionId !== item.transactionId
        || permit.roomKey !== item.roomKey || permit.roomId !== item.roomId
        || permit.ownerUserId !== item.ownerUserId || permit.agentUserId !== item.agentUserId
        || permit.membershipIncarnation !== item.targetMembershipIncarnation
        || permit.payloadSha256 !== welcome.sha256) {
        throw new Error("invalid_publish_authority");
      }

      // Transmit with stable per-intent Matrix transaction ID.
      const sent = await deps.matrix.sendText({
        roomId: item.roomId,
        agentUserId: item.agentUserId,
        transactionId: item.transactionId,
        intentId: item.intentId,
        body: welcome.body,
      });

      // Persist completion ONLY after verified delivery readback from Synapse.
      const verified = await deps.matrix.readEvent(item.roomId, sent.eventId);
      if (!verifyReadbackEvent(verified, {
        eventId: sent.eventId,
        transactionId: item.transactionId,
        intentId: item.intentId,
        roomId: item.roomId,
        senderUserId: item.agentUserId,
        payloadSha256: welcome.sha256,
      })) {
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: "readback_unverified",
        });
        return {
          intentId: item.intentId,
          companyId: item.companyId,
          action: item.action,
          result: "deferred_retry",
          earlyUserTurnObserved,
          reason: "readback_unverified",
        };
      }

      await deps.rpc("company_owner_dm_onboarding_complete", {
        p_intent_id: item.intentId,
        p_lease_id: item.leaseId,
        p_transaction_id: item.transactionId,
        p_room_id: item.roomId,
        p_event_id: verified.eventId,
        p_sender_user_id: item.agentUserId,
        p_payload_sha256: welcome.sha256,
        p_readback_verified: true,
      });

      return {
        intentId: item.intentId,
        companyId: item.companyId,
        action: item.action,
        result: "published",
        eventId: verified.eventId,
        earlyUserTurnObserved,
      };
    } catch (err) {
      const reason = err instanceof Error ? err.message.slice(0, 180) : "send_error";
      try {
        await deps.rpc("company_owner_dm_onboarding_release", {
          p_intent_id: item.intentId,
          p_lease_id: item.leaseId,
          p_outcome: "retry",
          p_reason: reason,
        });
      } catch {
        // Lease will expire naturally and recover cleanly on the next pass.
      }
      return {
        intentId: item.intentId,
        companyId: item.companyId,
        action: item.action,
        result: "deferred_retry",
        reason,
      };
    }
  };

  const outcomes: CompanyOwnerDmOnboardingPassOutcome[] = [];
  for (let i = 0; i < claimed.items.length; i += 4) {
    outcomes.push(...(await Promise.all(claimed.items.slice(i, i + 4).map(processItem))));
  }

  return outcomes;
}

/**
 * Trusted cloud-controller HTTP surface for S4 owner-DM onboarding worker operations:
 *   POST /onboarding-owner-dm/reconcile
 *   POST /onboarding-owner-dm/claim
 *   POST /onboarding-owner-dm/mark-publishing
 *   POST /onboarding-owner-dm/complete
 *   POST /onboarding-owner-dm/release
 */
export function companyOwnerDmOnboardingController(
  rpc: CompanyAIRpc,
  enabled: () => boolean,
) {
  return async (request: Request, path: readonly string[]): Promise<Response> => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      const { controller, digest } = companyAIControllerCredentials(request);
      if (findForbiddenHeader(request.headers, FORBIDDEN_CONTROLLER_HEADERS)) {
        throw new CompanyAIHandlerError(403, "denied");
      }
      const url = new URL(request.url);
      if (request.method !== "POST" || url.search || path.length !== 2 || path[0] !== "onboarding-owner-dm") {
        throw new CompanyAIHandlerError(400, "invalid");
      }

      const op = path[1]!;
      const body = await companyAIBody(request);

      if (op === "reconcile") {
        if (!exactKeys(body, ["schemaVersion"], ["limit"]) || body.schemaVersion !== 1
          || (Object.hasOwn(body, "limit") && (typeof body.limit !== "number" || !Number.isSafeInteger(body.limit) || body.limit < 1 || body.limit > 500))) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const args = Object.hasOwn(body, "limit") ? { limit: body.limit } : {};
        const result = await rpc("company_owner_dm_onboarding_controller", {
          p_controller: controller, p_credential_digest: digest, p_operation: "reconcile", p_args: args,
        });
        return companyAIReply(result);
      }

      if (op === "claim") {
        if (!exactKeys(body, ["schemaVersion"], ["limit", "leaseSeconds", "companyId"]) || body.schemaVersion !== 1
          || (Object.hasOwn(body, "limit") && (typeof body.limit !== "number" || !Number.isSafeInteger(body.limit) || body.limit < 1 || body.limit > 100))
          || (Object.hasOwn(body, "leaseSeconds") && (typeof body.leaseSeconds !== "number" || !Number.isSafeInteger(body.leaseSeconds) || body.leaseSeconds < 10 || body.leaseSeconds > 300))
          || (Object.hasOwn(body, "companyId") && body.companyId !== null && !UUID.test(String(body.companyId)))) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const args: ObjectValue = {};
        if (Object.hasOwn(body, "limit")) args.limit = body.limit;
        if (Object.hasOwn(body, "leaseSeconds")) args.leaseSeconds = body.leaseSeconds;
        if (Object.hasOwn(body, "companyId")) args.companyId = body.companyId;
        const result = parseClaimResponse(await rpc("company_owner_dm_onboarding_controller", {
          p_controller: controller, p_credential_digest: digest, p_operation: "claim", p_args: args,
        }));
        return companyAIReply(result);
      }

      if (op === "mark-publishing") {
        if (!exactKeys(body, [
          "schemaVersion", "intentId", "leaseId", "roomKey", "roomId",
          "payloadBody", "payloadSha256", "joinedUserIds",
        ]) || body.schemaVersion !== 1
          || !UUID.test(String(body.intentId))
          || !UUID.test(String(body.leaseId))
          || !UUID.test(String(body.roomKey))
          || !ROOM.test(String(body.roomId))
          || typeof body.payloadBody !== "string" || [...body.payloadBody].length < 1 || [...body.payloadBody].length > 2000
          || !SHA256_HEX.test(String(body.payloadSha256))
          || sha256Utf8(body.payloadBody) !== body.payloadSha256
          || !Array.isArray(body.joinedUserIds) || body.joinedUserIds.length !== 2
          || !body.joinedUserIds.every(u => typeof u === "string" && USER.test(u))) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const { schemaVersion: _v, ...args } = body;
        const result = await rpc("company_owner_dm_onboarding_controller", {
          p_controller: controller, p_credential_digest: digest, p_operation: "mark_publishing", p_args: args,
        });
        return companyAIReply(result);
      }

      if (op === "complete") {
        if (!exactKeys(body, [
          "schemaVersion", "intentId", "leaseId", "transactionId", "roomId",
          "eventId", "senderUserId", "payloadSha256", "readbackVerified",
        ]) || body.schemaVersion !== 1
          || !UUID.test(String(body.intentId))
          || !UUID.test(String(body.leaseId))
          || !OWNER_DM_TRANSACTION.test(String(body.transactionId))
          || !ROOM.test(String(body.roomId))
          || !EVENT.test(String(body.eventId))
          || !USER.test(String(body.senderUserId))
          || !SHA256_HEX.test(String(body.payloadSha256))
          || body.readbackVerified !== true) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const { schemaVersion: _v, ...args } = body;
        const result = await rpc("company_owner_dm_onboarding_controller", {
          p_controller: controller, p_credential_digest: digest, p_operation: "complete", p_args: args,
        });
        return companyAIReply(result);
      }

      if (op === "release") {
        if (!exactKeys(body, ["schemaVersion", "intentId", "leaseId", "outcome"], ["reason"])
          || body.schemaVersion !== 1
          || !UUID.test(String(body.intentId))
          || !UUID.test(String(body.leaseId))
          || !["retry", "fail", "suppress"].includes(String(body.outcome))
          || (Object.hasOwn(body, "reason") && body.reason !== null
            && (typeof body.reason !== "string" || body.reason.trim().length < 1 || body.reason.trim().length > 200))
          || (body.outcome === "suppress" && !SUPPRESSION_REASONS.has(String(body.reason ?? "")))) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const { schemaVersion: _v, ...args } = body;
        const result = await rpc("company_owner_dm_onboarding_controller", {
          p_controller: controller, p_credential_digest: digest, p_operation: "release", p_args: args,
        });
        return companyAIReply(result);
      }

      throw new CompanyAIHandlerError(400, "invalid");
    } catch (error) {
      return companyAIFailure(error);
    }
  };
}

/**
 * Authenticated Matrix native owner endpoint for `/api/matrix/v1/companies/[companyId]/onboarding`:
 *  - GET: read-only S4 convergence status so updated clients can select the company and
 *    track CoS chat readiness immediately after create without touching frozen 1.1/1.3/1.12 wires.
 *  - POST: retry post-create onboarding ONLY (`{ schemaVersion: 1, requestId, action: "retry" }`).
 */
export function companyOwnerDmOnboardingNative(
  rpc: CompanyAIRpc,
  enabled: () => boolean,
) {
  return async (
    actor: CompanyAIDomainIdentity,
    request: Request,
    companyId: string,
    action: "onboarding-status" | "onboarding-retry",
  ): Promise<Response> => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (!UUID.test(companyId)) throw new CompanyAIHandlerError(400, "invalid");
      const url = new URL(request.url);
      if (url.search) throw new CompanyAIHandlerError(400, "invalid");

      if (action === "onboarding-status") {
        if (request.method !== "GET" || (await request.text()).length !== 0) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const raw = await rpc("company_owner_dm_onboarding_status", {
          p_actor: actor.principal,
          p_company: companyId,
        });
        return companyAIReply(parseOnboardingStatusView(raw, companyId));
      }

      if (request.method !== "POST") throw new CompanyAIHandlerError(400, "invalid");
      const input = await companyAIBody(request);
      if (!exactKeys(input, ["schemaVersion", "requestId", "action"])
        || input.schemaVersion !== 1
        || typeof input.requestId !== "string" || !UUID.test(input.requestId)
        || input.action !== "retry") {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const raw = await rpc("company_owner_dm_onboarding_retry", {
        p_actor: actor.principal,
        p_company: companyId,
        p_request_id: input.requestId,
      });
      return companyAIReply(parseOnboardingStatusView(raw, companyId));
    } catch (error) {
      return companyAIFailure(error);
    }
  };
}
