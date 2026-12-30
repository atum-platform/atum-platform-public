import {
  CHATGPT_RELAY_PROFILE,
  ChatGptRelayDisableSchema,
  ChatGptRelayEnableSchema,
  ChatGptRelayStatusSchema,
  type ChatGptRelayStatus,
} from "@atum/protocol";

import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

export type MatrixChatGptRelayResource = "chatgpt-relay" |
  { kind: "chatgpt-relay"; action: "enable" | "disable" };

function status(value: unknown): ChatGptRelayStatus {
  const parsed = ChatGptRelayStatusSchema.safeParse(value);
  if (!parsed.success) throw new CloudAuthorityError(503, "unavailable");
  return parsed.data;
}

/** Owner-only relay selection. Bodies never contain OAuth material; the device is an active
 * owner enrollment and the model list is safe metadata discovered by Hermes on that Mac. */
export function chatGptRelay(rpc: Rpc) {
  return async (owner: DomainIdentity, request: Request, resource: MatrixChatGptRelayResource): Promise<Response> => {
    try {
      const action = typeof resource === "string" ? "status" : resource.action;
      if (action === "status") {
        if (request.method !== "GET" || new URL(request.url).search || request.body !== null) {
          throw new CloudAuthorityError(400, "invalid");
        }
        return cloudReply(status(await rpc("chatgpt_relay_status", { p_owner: owner.principal })));
      }
      if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
      if (action === "enable") {
        const parsed = ChatGptRelayEnableSchema.safeParse(await cloudBody(request, 64 * 1024));
        if (!parsed.success || parsed.data.profile !== CHATGPT_RELAY_PROFILE) throw new CloudAuthorityError(400, "invalid");
        return cloudReply(status(await rpc("chatgpt_relay_enable", {
          p_owner: owner.principal, p_input: parsed.data,
        })));
      }
      const parsed = ChatGptRelayDisableSchema.safeParse(await cloudBody(request, 4096));
      if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
      const result = await rpc("chatgpt_relay_disable", { p_owner: owner.principal, p_input: parsed.data });
      if (result && typeof result === "object" && !Array.isArray(result) && "_chatgptRelayError" in result) {
        const error = (result as { _chatgptRelayError?: { reason?: unknown; revision?: unknown } })._chatgptRelayError;
        if (error?.reason === "revision_conflict" && Number.isSafeInteger(error.revision)) {
          throw new CloudAuthorityError(409, "revision_conflict", Number(error.revision));
        }
        throw new CloudAuthorityError(503, "unavailable");
      }
      return cloudReply(status(result));
    } catch (error) {
      return cloudFailure(error);
    }
  };
}
