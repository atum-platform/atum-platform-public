import "server-only";

import {
  BOT_API_PAIRWISE_ID_MAX,
  BotApiChatResolveResponseSchema,
  BotApiCredentialRecordSchema,
  BotApiHealthSummarySchema,
  BotApiIngressAdmitResponseSchema,
  BotApiMediaResponseSchema,
  BotApiOutboundClaimResponseSchema,
  BotApiOutboundIdempotencyLookupResponseSchema,
  BotApiOutboundLeaseResponseSchema,
  BotApiOutboundPublishResponseSchema,
  BotApiOutboundReserveResponseSchema,
  BotApiRateLimitCheckResponseSchema,
  BotApiWebhookClaimResponseSchema,
  BotApiWebhookCompleteResponseSchema,
  BotApiWebhookInfoReadResponseSchema,
  BotApiWebhookSetResponseSchema,
  BotApiOperatorSetModeResponseSchema,
} from "@atum/protocol/bot-api";
import { z } from "zod";
import { isBotApiChipRefreshEmitEnabled } from "./chips";

import { createServiceRoleClient } from "@/lib/supabase/service";
import { BotApiHttpError, mapRpcError } from "./errors";

type RpcArguments = Record<string, unknown>;
type RpcResult = { data: unknown; error: unknown };
export type BotApiRpcClient = {
  schema(name: "atum"): {
    rpc(name: string, args: RpcArguments): PromiseLike<RpcResult>;
  };
};

const uuid = z.string().uuid();
const tokenAuthentication = z.strictObject({
  app_id: uuid,
  bot_id: uuid,
  key_id: z.string().regex(/^[A-Za-z0-9]{12}$/u),
  access_epoch: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
});
const appRegistration = z.strictObject({
  app_id: uuid,
  bot_id: uuid,
  mode: z.enum(["legacy_turn", "bot_api"]),
});
const pairwiseId = z.number().int().positive().max(BOT_API_PAIRWISE_ID_MAX);
const accessRevocation = z.strictObject({
  app_id: uuid,
  access_epoch: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  revoked: z.boolean(),
});
const operatorEndpointState = z.strictObject({
  config_epoch: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  state: z.enum(["paused", "active"]),
});
const operatorDeliveryState = z.strictObject({
  state: z.enum(["dead_letter", "retry"]),
  update_id: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
});
const pruneCounts = z.record(z.string(), z.number().int().nonnegative());
const chatChipsSetResult = z.strictObject({
  conflict: z.boolean(),
  conflict_reason: z.enum(["revision_mismatch", "binding_revision_mismatch"]).optional(),
  revision: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
  binding_revision: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER).optional(),
  unchanged: z.boolean(),
});

async function call<T>(client: BotApiRpcClient, name: string, args: RpcArguments, schema: z.ZodType<T>): Promise<T> {
  const { data, error } = await client.schema("atum").rpc(name, args);
  if (error) throw mapRpcError(error);
  const parsed = schema.safeParse(data);
  if (!parsed.success) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  return parsed.data;
}

/**
 * One-for-one mirror of the frozen §7 SQL contract. Method-specific public
 * Bot API helpers do not belong here: every method below maps to one
 * `atum.bot_api_*` function with the exact v1.1 argument names.
 */
export interface BotApiRpcAdapter {
  appRegister(appId: string): Promise<z.infer<typeof appRegistration>>;
  tokenPut(input: {
    appId: string;
    keyId: string;
    digest: string;
    expiresAt: string | null;
    predecessorKeyId: string | null;
    revokePredecessorAt: string | null;
  }): Promise<z.infer<typeof BotApiCredentialRecordSchema>>;
  tokenAuthenticate(keyId: string, digest: string): Promise<z.infer<typeof tokenAuthentication>>;
  tokenRevoke(appId: string, keyId: string): Promise<boolean>;
  pairwiseId(appId: string, kind: string, principalRef: string): Promise<number>;
  ingressAdmit(input: {
    appId: string;
    sourceTransport: string;
    roomRef: string;
    eventRef: string;
    sourceKind: string;
    admittedRoomRef: string;
    draft: Record<string, unknown> | null;
  }): Promise<z.infer<typeof BotApiIngressAdmitResponseSchema>>;
  webhookSet(input: {
    appId: string;
    expectedEpoch: number;
    url: string | null;
    secretToken: string | null;
    allowedUpdates: readonly string[];
    dropPending: boolean;
    maxConnections: number;
  }): Promise<z.infer<typeof BotApiWebhookSetResponseSchema>>;
  chatChipsRevisionSource?(appId: string, versionId: string, chatId: number): Promise<{
    revision: number; binding_revision: number; source: "set" | "dismiss" | null;
  }>;
  webhookInfo(appId: string): Promise<z.infer<typeof BotApiWebhookInfoReadResponseSchema>>;
  webhookClaim(appId: string, leaseOwner: string, limit: number): Promise<z.infer<typeof BotApiWebhookClaimResponseSchema>>;
  webhookComplete(input: {
    appId: string;
    deliveryId: string;
    leaseOwner: string;
    leaseFence: number;
    configEpoch: number;
    outcome: string;
    retryAt: string | null;
    reason: string | null;
    httpStatus: number | null;
  }): Promise<z.infer<typeof BotApiWebhookCompleteResponseSchema>>;
  chatResolve(appId: string, chatId: number): Promise<z.infer<typeof BotApiChatResolveResponseSchema>>;
  outboundReserve(input: {
    appId: string;
    botId: string;
    chatId: number;
    roomRef: string;
    method: string;
    request: Record<string, unknown>;
    requestSha256: string;
    idempotencyKey: string | null;
    deviceGeneration: number;
  }): Promise<z.infer<typeof BotApiOutboundReserveResponseSchema>>;
  outboundIdempotencyLookup(appId: string, idempotencyKey: string, requestSha256: string):
    Promise<z.infer<typeof BotApiOutboundIdempotencyLookupResponseSchema>>;
  outboundLease(appId: string, outboundId: string, owner: string): Promise<z.infer<typeof BotApiOutboundLeaseResponseSchema>>;
  outboundClaim(appId: string, owner: string, limit: number): Promise<z.infer<typeof BotApiOutboundClaimResponseSchema>>;
  outboundPublish(input: {
    appId: string;
    botId: string;
    outboundId: string;
    owner: string;
    fence: number;
    outcome: string;
    matrixEventRef: string | null;
  }): Promise<z.infer<typeof BotApiOutboundPublishResponseSchema>>;
  mediaFetch(appId: string, fileId: string): Promise<z.infer<typeof BotApiMediaResponseSchema>>;
  mediaResolvePath(filePath: string): Promise<z.infer<typeof BotApiMediaResponseSchema>>;
  rateLimitCheck(appId: string, bucket: "token_api" | "chat_send" | "chat_action" | "chat_chips" | "webhook_config",
    subject: string, cost: number): Promise<z.infer<typeof BotApiRateLimitCheckResponseSchema>>;
  chatChipsSet?(input: {
    appId: string;
    expectedAppVersionId: string;
    chatId: number;
    chips: readonly Record<string, unknown>[];
    contentSha256: string;
    expectedRevision: number | null;
    expectedBindingRevision?: number | null;
    expiresAt: string | null;
  }): Promise<z.infer<typeof chatChipsSetResult>>;
  failedTokenRateLimitCheck(bucket: "failed_token_ip" | "failed_token_key", subject: string, cost: number): Promise<z.infer<typeof BotApiRateLimitCheckResponseSchema>>;
  operatorPause(appId: string, reason: string): Promise<z.infer<typeof operatorEndpointState>>;
  operatorResume(appId: string, reason: string): Promise<z.infer<typeof operatorEndpointState>>;
  operatorDrop(appId: string, deliveryId: string, reason: string): Promise<z.infer<typeof operatorDeliveryState>>;
  operatorReplay(appId: string, deliveryId: string, reason: string): Promise<z.infer<typeof operatorDeliveryState>>;
  operatorSetMode(appId: string, mode: "legacy_turn" | "bot_api", reason: string):
    Promise<z.infer<typeof BotApiOperatorSetModeResponseSchema>>;
  health(appId: string): Promise<z.infer<typeof BotApiHealthSummarySchema>>;
  accessRevoke(appId: string): Promise<z.infer<typeof accessRevocation>>;
  prune(now: string, limit: number): Promise<Record<string, number>>;
}

export function createBotApiRpcAdapter(
  client = createServiceRoleClient() as unknown as BotApiRpcClient | null,
): BotApiRpcAdapter {
  if (!client) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  return {
    appRegister: (appId) => call(client, "bot_api_app_register", { p_app: appId }, appRegistration),
    tokenPut: (input) => call(client, "bot_api_token_put", {
      p_app: input.appId,
      p_key_id: input.keyId,
      p_digest: input.digest,
      p_expires_at: input.expiresAt,
      p_predecessor_key_id: input.predecessorKeyId,
      p_revoke_predecessor_at: input.revokePredecessorAt,
    }, BotApiCredentialRecordSchema),
    tokenAuthenticate: (keyId, digest) => call(client, "bot_api_token_authenticate", {
      p_key_id: keyId,
      p_digest: digest,
    }, tokenAuthentication),
    tokenRevoke: (appId, keyId) => call(client, "bot_api_token_revoke", {
      p_app: appId,
      p_key_id: keyId,
    }, z.boolean()),
    pairwiseId: (appId, kind, principalRef) => call(client, "bot_api_pairwise_id", {
      p_app: appId,
      p_kind: kind,
      p_principal_ref: principalRef,
    }, pairwiseId),
    ingressAdmit: (input) => call(client, "bot_api_ingress_admit", {
      p_app: input.appId,
      p_source_transport: input.sourceTransport,
      p_room_ref: input.roomRef,
      p_event_ref: input.eventRef,
      p_source_kind: input.sourceKind,
      p_admitted_room_ref: input.admittedRoomRef,
      p_draft: input.draft,
    }, BotApiIngressAdmitResponseSchema),
    webhookSet: (input) => call(client, "bot_api_webhook_set", {
      p_app: input.appId,
      p_expected_epoch: input.expectedEpoch,
      p_url: input.url,
      p_secret_token: input.secretToken,
      p_allowed_updates: input.allowedUpdates,
      p_drop_pending: input.dropPending,
      p_max_connections: input.maxConnections,
    }, BotApiWebhookSetResponseSchema),
    webhookInfo: (appId) => call(client, "bot_api_webhook_info", {
      p_app: appId, ...(isBotApiChipRefreshEmitEnabled() ? { p_include_refresh: true } : {}),
    }, BotApiWebhookInfoReadResponseSchema),
    chatChipsRevisionSource: (appId, versionId, chatId) => call(client, "bot_api_chat_chips_revision_source", {
      p_app: appId, p_expected_app_version_id: versionId, p_chat_id: chatId,
    }, z.strictObject({
      revision: z.number().int().nonnegative(), binding_revision: z.number().int().nonnegative(),
      source: z.enum(["set", "dismiss"]).nullable(),
    })),
    webhookClaim: (appId, leaseOwner, limit) => call(client, "bot_api_webhook_claim", {
      p_app: appId,
      p_lease_owner: leaseOwner,
      p_limit: limit,
    }, BotApiWebhookClaimResponseSchema),
    webhookComplete: (input) => call(client, "bot_api_webhook_complete", {
      p_app: input.appId,
      p_delivery: input.deliveryId,
      p_lease_owner: input.leaseOwner,
      p_lease_fence: input.leaseFence,
      p_config_epoch: input.configEpoch,
      p_outcome: input.outcome,
      p_retry_at: input.retryAt,
      p_reason: input.reason,
      p_http_status: input.httpStatus,
    }, BotApiWebhookCompleteResponseSchema),
    chatResolve: (appId, chatId) => call(client, "bot_api_chat_resolve", {
      p_app: appId,
      p_chat_id: chatId,
    }, BotApiChatResolveResponseSchema),
    outboundReserve: (input) => call(client, "bot_api_outbound_reserve", {
      p_app: input.appId,
      p_bot_id: input.botId,
      p_chat_id: input.chatId,
      p_room_ref: input.roomRef,
      p_method: input.method,
      p_request: input.request,
      p_request_sha256: input.requestSha256,
      p_idempotency_key: input.idempotencyKey,
      p_device_generation: input.deviceGeneration,
    }, BotApiOutboundReserveResponseSchema),
    outboundIdempotencyLookup: (appId, idempotencyKey, requestSha256) => call(
      client,
      "bot_api_outbound_idempotency_lookup",
      { p_app: appId, p_idempotency_key: idempotencyKey, p_request_sha256: requestSha256 },
      BotApiOutboundIdempotencyLookupResponseSchema,
    ),
    outboundLease: (appId, outboundId, owner) => call(client, "bot_api_outbound_lease", {
      p_app: appId,
      p_outbound: outboundId,
      p_owner: owner,
    }, BotApiOutboundLeaseResponseSchema),
    outboundClaim: (appId, owner, limit) => call(client, "bot_api_outbound_claim", {
      p_app: appId,
      p_owner: owner,
      p_limit: limit,
    }, BotApiOutboundClaimResponseSchema),
    outboundPublish: (input) => call(client, "bot_api_outbound_publish", {
      p_app: input.appId,
      p_bot_id: input.botId,
      p_outbound: input.outboundId,
      p_owner: input.owner,
      p_fence: input.fence,
      p_outcome: input.outcome,
      p_matrix_event_ref: input.matrixEventRef,
    }, BotApiOutboundPublishResponseSchema),
    mediaFetch: (appId, fileId) => call(client, "bot_api_media_fetch", {
      p_app: appId,
      p_file_id: fileId,
    }, BotApiMediaResponseSchema),
    mediaResolvePath: (filePath) => call(client, "bot_api_media_resolve_path", {
      p_file_path: filePath,
    }, BotApiMediaResponseSchema),
    rateLimitCheck: (appId, bucket, subject, cost) => call(client, "bot_api_ratelimit_check", {
      p_app: appId,
      p_bucket: bucket,
      p_subject: subject,
      p_cost: cost,
    }, BotApiRateLimitCheckResponseSchema),
    chatChipsSet: (input) => call(client, "bot_api_chat_chips_set", {
      p_app: input.appId,
      p_expected_app_version_id: input.expectedAppVersionId,
      p_chat_id: input.chatId,
      p_chips: input.chips,
      p_content_sha256: input.contentSha256,
      p_expected_revision: input.expectedRevision,
      p_expires_at: input.expiresAt,
      p_expected_binding_revision: input.expectedBindingRevision ?? null,
    }, chatChipsSetResult),
    failedTokenRateLimitCheck: (bucket, subject, cost) => call(client, "bot_api_failed_token_ratelimit_check", {
      p_bucket: bucket,
      p_subject: subject,
      p_cost: cost,
    }, BotApiRateLimitCheckResponseSchema),
    operatorPause: (appId, reason) => call(client, "bot_api_operator_pause", {
      p_app: appId,
      p_reason: reason,
    }, operatorEndpointState),
    operatorResume: (appId, reason) => call(client, "bot_api_operator_resume", {
      p_app: appId,
      p_reason: reason,
    }, operatorEndpointState),
    operatorDrop: (appId, deliveryId, reason) => call(client, "bot_api_operator_drop", {
      p_app: appId,
      p_delivery: deliveryId,
      p_reason: reason,
    }, operatorDeliveryState),
    operatorReplay: (appId, deliveryId, reason) => call(client, "bot_api_operator_replay", {
      p_app: appId,
      p_delivery: deliveryId,
      p_reason: reason,
    }, operatorDeliveryState),
    operatorSetMode: (appId, mode, reason) => call(client, "bot_api_operator_set_mode", {
      p_app: appId,
      p_mode: mode,
      p_reason: reason,
    }, BotApiOperatorSetModeResponseSchema),
    health: (appId) => call(client, "bot_api_health", { p_app: appId }, BotApiHealthSummarySchema),
    accessRevoke: (appId) => call(client, "bot_api_access_revoke", { p_app: appId }, accessRevocation),
    prune: (now, limit) => call(client, "bot_api_prune", { p_now: now, p_limit: limit }, pruneCounts),
  };
}

export type BotApiAuthentication = z.infer<typeof tokenAuthentication>;
