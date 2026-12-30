import {
  ConversationCreationRequestSchema,
  ConversationCreationResponseSchema,
  serializeConversationCreationFingerprintInput,
} from "@atum/protocol";
import { createHash } from "node:crypto";

export type ProviderRpcResult = {
  result_status: string;
  result_event_id: string | null;
  result_conversation_id: string | null;
  result_created_at: string | null;
  result_retry_after_seconds: number | null;
};

export function conversationRequestFingerprint(sourceAppId: string, request: unknown) {
  const parsed = ConversationCreationRequestSchema.parse(request);
  return createHash("sha256")
    .update(serializeConversationCreationFingerprintInput(sourceAppId, parsed))
    .digest("hex");
}

export function conversationCreationResponse(request: unknown, result: ProviderRpcResult) {
  const parsed = ConversationCreationRequestSchema.parse(request);
  return ConversationCreationResponseSchema.parse({
    protocol: 0,
    conversation_id: result.result_conversation_id,
    external_ref: parsed.external_ref,
    mode: parsed.mode,
    policy_id: parsed.policy_id,
    created_at: result.result_created_at,
    replayed: result.result_status === "replayed",
  });
}
