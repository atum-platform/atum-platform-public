import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIFailure,
  companyAIReply,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";
import { companyOwnerDmOnboardingController } from "./company-onboarding-s4.ts";

export {
  COMPANY_S4_ONBOARDING_PROFILE,
  buildOwnerDmWelcomeMessage,
  companyOwnerDmOnboardingController,
  companyOwnerDmOnboardingNative,
  parseClaimResponse,
  parseOnboardingStatusView,
  runCompanyOwnerDmOnboardingPass,
  sha256Utf8,
  type CompanyOwnerDmOnboardingClaimItem,
  type CompanyOwnerDmOnboardingMatrixPort,
  type CompanyOwnerDmOnboardingPassOutcome,
  type CompanyOwnerDmOnboardingStatusView,
  type CompanyOwnerDmOnboardingWorkerDeps,
  type CompanyOwnerDmWelcomeMessage,
  type CompanyS4Action,
  type CompanyS4Locale,
  type CompanyS4SetupStatus,
  type MatrixOnboardingEvent,
} from "./company-onboarding-s4.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
const ROOM = /^![!-9;-~]{1,255}:[!-~]{1,255}$/u;
const USER = /^@[!-9;-~]{1,255}:[!-~]{1,255}$/u;
const EVENT = /^\$[!-~]{1,511}$/u;
const TRANSACTION = /^atum-company-welcome-[a-f0-9]{32}$/u;

type ObjectValue = Record<string, unknown>;
const object = (value: unknown): value is ObjectValue =>
  value !== null && typeof value === "object" && !Array.isArray(value);

function exact(value: ObjectValue, keys: readonly string[]) {
  const actual = Object.keys(value).sort();
  const expected = [...keys].sort();
  return actual.length === expected.length && actual.every((key, index) => key === expected[index]);
}

function welcomeItem(value: unknown): ObjectValue {
  if (!object(value) || !exact(value, ["schemaVersion", "intentId", "companyId", "executorId",
    "agentPrincipal", "agentUserId", "channelId", "roomId", "transactionId", "locale", "body",
    "boardTarget"]) || value.schemaVersion !== 1
    || !["intentId", "companyId", "executorId", "agentPrincipal", "channelId"].every(key => UUID.test(String(value[key])))
    || !USER.test(String(value.agentUserId)) || !ROOM.test(String(value.roomId))
    || !TRANSACTION.test(String(value.transactionId))
    || !["en", "vi", "ja", "zh", "zh-hant"].includes(String(value.locale))
    || typeof value.body !== "string" || [...value.body].length < 1 || [...value.body].length > 240
    || !object(value.boardTarget) || !exact(value.boardTarget, ["companyId", "boardId", "cardId"])
    || value.boardTarget.companyId !== value.companyId
    || !UUID.test(String(value.boardTarget.boardId))
    || value.boardTarget.cardId !== null && !UUID.test(String(value.boardTarget.cardId))) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  return value;
}

function workPage(value: unknown): ObjectValue {
  if (!object(value) || !exact(value, ["schemaVersion", "items", "nextCursor"])
    || value.schemaVersion !== 1 || !Array.isArray(value.items) || value.items.length > 100
    || value.nextCursor !== null && !UUID.test(String(value.nextCursor))) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  const items = value.items.map(welcomeItem);
  if (new Set(items.map(item => item.intentId)).size !== items.length
    || new Set(items.map(item => item.transactionId)).size !== items.length) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  return { schemaVersion: 1, items, nextCursor: value.nextCursor };
}

function commitReceipt(value: unknown, intentId: string): ObjectValue {
  if (!object(value) || !exact(value, ["schemaVersion", "intentId", "state", "duplicate"])
    || value.schemaVersion !== 1 || value.intentId !== intentId || value.state !== "published"
    || typeof value.duplicate !== "boolean") throw new CompanyAIHandlerError(503, "unavailable");
  return value;
}

export interface CompanyOnboardingControllerHandler {
  (request: Request, path: readonly string[]): Promise<Response>;
}

/**
 * Hands the persisted creation welcome to the existing Company AI controller.
 * The controller sends the exact body with the returned Matrix transaction ID,
 * then commits the observed event ID. No model or funding authority is involved.
 */
export function companyOnboardingController(
  rpc: CompanyAIRpc,
  enabled: () => boolean,
): CompanyOnboardingControllerHandler {
  const ownerDm = companyOwnerDmOnboardingController(rpc, enabled);
  return async (request, path) => {
    if (path[0] === "onboarding-owner-dm") {
      return ownerDm(request, path);
    }
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      const { controller, digest } = companyAIControllerCredentials(request);
      if (path.length !== 1 || path[0] !== "onboarding-welcome"
        || ["x-atum-company", "x-atum-channel", "x-atum-room", "x-atum-agent"]
          .some(header => request.headers.has(header))) throw new CompanyAIHandlerError(400, "invalid");
      const url = new URL(request.url);
      if (request.method === "GET") {
        if ([...url.searchParams.keys()].some(key => key !== "cursor")
          || url.searchParams.getAll("cursor").length > 1 || (await request.text()).length !== 0) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const cursor = url.searchParams.get("cursor");
        if (cursor !== null && !UUID.test(cursor)) throw new CompanyAIHandlerError(400, "invalid");
        return companyAIReply(workPage(await rpc("company_onboarding_welcome_work", {
          p_controller: controller, p_credential_digest: digest, p_cursor: cursor,
        })));
      }
      if (request.method !== "POST" || url.search) throw new CompanyAIHandlerError(400, "invalid");
      const input = await companyAIBody(request);
      if (!exact(input, ["schemaVersion", "intentId", "transactionId", "roomId", "eventId"])
        || input.schemaVersion !== 1 || !UUID.test(String(input.intentId))
        || !TRANSACTION.test(String(input.transactionId)) || !ROOM.test(String(input.roomId))
        || !EVENT.test(String(input.eventId))) throw new CompanyAIHandlerError(400, "invalid");
      const result = await rpc("company_onboarding_welcome_commit", {
        p_controller: controller, p_credential_digest: digest, p_input: input,
      });
      return companyAIReply(commitReceipt(result, String(input.intentId)));
    } catch (error) {
      return companyAIFailure(error);
    }
  };
}
